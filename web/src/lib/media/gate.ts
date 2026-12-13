// The media gate, /m/<id>/<version>/<path> (SHARING.md §7, WEB-9). Media has
// no public address: every file needs the short-lived pkm_<id> cookie the
// watch page gets after its access check.
import { and, eq } from "drizzle-orm";
import { RelativePath } from "../api/contract";
import { mediaCookieName, parseCookies, readMediaClaims } from "../cookies";
import { rendition, uploadFile, version, video, type CaptionTrack } from "../db/schema";
import type { Deps } from "../deps";
import { isVideoId } from "../videos";
import { captionPlaylistPath, chaptersVtt, masterPlaylist, subtitlesPlaylist } from "./playlist";
import { parseRange } from "./range";
import { mediaKey, type MediaBucket } from "./store";

const CONTENT_TYPES: Record<string, string> = {
  m3u8: "application/vnd.apple.mpegurl",
  mp4: "video/mp4",
  m4s: "video/mp4",
  m4a: "audio/mp4",
  vtt: "text/vtt; charset=utf-8",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  png: "image/png",
  json: "application/json; charset=utf-8",
};

const IMMUTABLE = "private, max-age=3600";
const GENERATED = "private, no-cache";

export function contentTypeFor(path: string): string | null {
  const ext = path.slice(path.lastIndexOf(".") + 1).toLowerCase();
  return CONTENT_TYPES[ext] ?? null;
}

function text(status: number, message: string): Response {
  return new Response(message, {
    status,
    headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" },
  });
}

function generated(request: Request, body: string, contentType: string): Response {
  return new Response(request.method === "HEAD" ? null : body, {
    headers: { "Content-Type": contentType, "Cache-Control": GENERATED, "X-Content-Type-Options": "nosniff" },
  });
}

/** Streams an R2 object, honouring a single byte range. */
export async function streamObject(
  media: MediaBucket,
  key: string,
  request: Request,
  headers: Record<string, string>,
): Promise<Response> {
  const base = { "Accept-Ranges": "bytes", "X-Content-Type-Options": "nosniff", ...headers };
  const rangeHeader = request.headers.get("range");
  if (rangeHeader || request.method === "HEAD") {
    const head = await media.head(key);
    if (!head) return text(404, "Not found.");
    const range = parseRange(rangeHeader, head.size);
    if (range === "unsatisfiable") {
      return new Response(null, { status: 416, headers: { ...base, "Content-Range": `bytes */${head.size}` } });
    }
    if (request.method === "HEAD") {
      return new Response(null, { headers: { ...base, "Content-Length": String(head.size), ETag: head.httpEtag } });
    }
    if (range) {
      const length = range.end - range.start + 1;
      const part = await media.get(key, { range: { offset: range.start, length } });
      if (!part) return text(404, "Not found.");
      return new Response(part.body, {
        status: 206,
        headers: {
          ...base,
          "Content-Length": String(length),
          "Content-Range": `bytes ${range.start}-${range.end}/${head.size}`,
          ETag: head.httpEtag,
        },
      });
    }
  }
  const object = await media.get(key);
  if (!object) return text(404, "Not found.");
  return new Response(object.body, { headers: { ...base, "Content-Length": String(object.size), ETag: object.httpEtag } });
}

function captionSegmentUri(track: CaptionTrack): string {
  return track.path.startsWith("captions/") ? track.path.slice("captions/".length) : `../${track.path}`;
}

export interface MediaParams {
  id: string;
  version: string;
  path: string[];
}

export async function handleMediaRequest(request: Request, deps: Deps, params: MediaParams): Promise<Response> {
  if (request.method !== "GET" && request.method !== "HEAD") return text(405, "Method not allowed.");
  const number = Number(params.version);
  const path = params.path.join("/");
  if (!isVideoId(params.id) || !Number.isSafeInteger(number) || number < 1 || !RelativePath.safeParse(path).success) {
    return text(404, "Not found.");
  }
  const contentType = contentTypeFor(path);
  if (!contentType) return text(404, "Not found.");

  const cookies = parseCookies(request.headers.get("cookie"));
  const claims = await readMediaClaims(deps.config.mediaSecret, cookies.get(mediaCookieName(params.id)), {
    videoId: params.id,
    version: number,
    now: deps.now(),
  });
  if (!claims) return text(403, "Open the video's page to watch it.");

  const key = mediaKey(params.id, number, path);
  const captionMatch = /^captions\/([^/]+)\.m3u8$/.exec(path);
  const needsRows = path === "master.m3u8" || captionMatch || path === "chapters.vtt" || path === "download.mp4";
  if (!needsRows) {
    // Segments, init files, media playlists, captions, previews: straight from R2.
    return streamObject(deps.media, key, request, { "Content-Type": contentType, "Cache-Control": IMMUTABLE });
  }

  const [row] = await deps.db
    .select({ video, version })
    .from(version)
    .innerJoin(video, eq(version.videoId, video.id))
    .where(and(eq(version.videoId, params.id), eq(version.number, number)));
  if (!row) return text(404, "Not found.");

  const uploadedCaptions = async (): Promise<CaptionTrack[]> => {
    if (row.version.captions.length === 0) return [];
    const files = await deps.db
      .select({ path: uploadFile.path, uploadedAt: uploadFile.uploadedAt })
      .from(uploadFile)
      .where(eq(uploadFile.versionId, row.version.id));
    const done = new Set(files.filter((f) => f.uploadedAt).map((f) => f.path));
    return row.version.captions.filter((c) => done.has(c.path));
  };

  if (path === "master.m3u8") {
    const ready = await deps.db
      .select()
      .from(rendition)
      .where(and(eq(rendition.versionId, row.version.id), eq(rendition.ready, true)));
    if (ready.length === 0) return text(404, "This version isn't ready yet.");
    return generated(request, masterPlaylist(ready, await uploadedCaptions()), contentType);
  }

  if (captionMatch) {
    const track = (await uploadedCaptions()).find((c) => captionPlaylistPath(c.language) === path);
    if (!track) return text(404, "Not found.");
    return generated(request, subtitlesPlaylist(captionSegmentUri(track), row.video.duration), contentType);
  }

  if (path === "chapters.vtt" && row.version.chapters.length > 0) {
    // Chapters can be edited on the site, so the stored ones win over the uploaded file.
    return generated(request, chaptersVtt(row.version.chapters, row.video.duration), contentType);
  }

  if (path === "download.mp4") {
    if (!row.video.allowDownload) return text(403, "Downloads are off for this video.");
    const name = row.video.title.replace(/[^\p{L}\p{N} ._-]+/gu, "").trim().slice(0, 80) || "video";
    return streamObject(deps.media, key, request, {
      "Content-Type": contentType,
      "Cache-Control": IMMUTABLE,
      "Content-Disposition": `attachment; filename="${name.replace(/[^\x20-\x7e]/g, "_")}.mp4"; filename*=UTF-8''${encodeURIComponent(name)}.mp4`,
    });
  }

  return streamObject(deps.media, key, request, { "Content-Type": contentType, "Cache-Control": IMMUTABLE });
}
