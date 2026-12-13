// Versions of a video: manifest, upload URLs, completion, activation and
// clean-up (SHARING.md §5). No interactive transactions (Neon over HTTP):
// every step is a single statement or safe to repeat.
import { and, asc, eq, inArray, isNull, lt, max, ne, or, sql } from "drizzle-orm";
import type { CompleteJson, Manifest, UploadJson } from "./api/contract";
import { iso } from "./api/http";
import { randomId } from "./crypto";
import { rendition, uploadFile, version, video, type Rendition, type Version, type Video } from "./db/schema";
import type { Deps } from "./deps";
import { targetRendition, shortSide } from "./media/playlist";
import { deleteKeys, deletePrefix, mediaKey, versionPrefix } from "./media/store";
import { UPLOAD_URL_SECONDS } from "./media/uploads";
import { isUniqueViolation, normalizeChapters } from "./videos";

/** A retired version's files stay an hour, for viewers still on it. */
export const RETIRED_GRACE_MS = 60 * 60 * 1000;

function renditionOf(path: string, names: Set<string>): string | null {
  const first = path.split("/")[0]!;
  return path.includes("/") && names.has(first) ? first : null;
}

export async function findVersion(deps: Deps, videoId: string, number: number): Promise<Version | null> {
  if (!Number.isSafeInteger(number) || number < 1) return null;
  const [row] = await deps.db.select().from(version).where(and(eq(version.videoId, videoId), eq(version.number, number)));
  return row ?? null;
}

/** Records a new version (v+1) and its manifest. */
export async function openVersion(deps: Deps, row: Video, manifest: Manifest): Promise<Version> {
  const names = new Set(manifest.renditions.map((r) => r.name));
  for (let attempt = 0; ; attempt++) {
    const [{ latest } = { latest: null }] = await deps.db
      .select({ latest: max(version.number) })
      .from(version)
      .where(eq(version.videoId, row.id));
    const id = randomId();
    try {
      const [created] = await deps.db
        .insert(version)
        .values({
          id,
          videoId: row.id,
          number: (latest ?? 0) + 1,
          chapters: normalizeChapters(manifest.chapters),
          captions: manifest.captions,
        })
        .returning();
      await deps.db.insert(rendition).values(manifest.renditions.map((r) => ({ ...r, versionId: id })));
      for (let i = 0; i < manifest.files.length; i += 500) {
        await deps.db.insert(uploadFile).values(
          manifest.files.slice(i, i + 500).map((f) => ({
            versionId: id,
            path: f.path,
            rendition: renditionOf(f.path, names),
            size: f.size,
            sha256: f.sha256,
          })),
        );
      }
      return created!;
    } catch (error) {
      // Two versions opened at once: the second takes the next number.
      if (attempt < 3 && isUniqueViolation(error)) continue;
      throw error;
    }
  }
}

export async function signUploads(
  deps: Deps,
  row: Video,
  ver: Version,
  files: { path: string; size: number }[],
): Promise<UploadJson[]> {
  const expiresAt = new Date(deps.now().getTime() + UPLOAD_URL_SECONDS * 1000);
  return Promise.all(
    files.map(async (f) => {
      const signed = await deps.signer.sign(mediaKey(row.id, ver.number, f.path), f.size, expiresAt);
      return { path: f.path, url: signed.url, method: "PUT" as const, headers: signed.headers, expiresAt: iso(expiresAt) };
    }),
  );
}

export async function filesByPath(deps: Deps, ver: Version, paths: string[]) {
  const unique = [...new Set(paths)];
  if (unique.length === 0) return new Map<string, typeof uploadFile.$inferSelect>();
  const rows = await deps.db
    .select()
    .from(uploadFile)
    .where(and(eq(uploadFile.versionId, ver.id), inArray(uploadFile.path, unique)));
  return new Map(rows.map((r) => [r.path, r]));
}

/** Checks each reported file's size in R2, records the ones that match, then updates readiness. */
export async function completeUploads(deps: Deps, row: Video, ver: Version, paths: string[]): Promise<CompleteJson> {
  const known = await filesByPath(deps, ver, paths);
  const rejected: CompleteJson["rejected"] = [];
  const confirmed: string[] = [];
  const unique = [...new Set(paths)];
  for (let i = 0; i < unique.length; i += 25) {
    await Promise.all(
      unique.slice(i, i + 25).map(async (path) => {
        const file = known.get(path);
        if (!file) return void rejected.push({ path, reason: "unknown_path" });
        if (file.uploadedAt) return;
        const object = await deps.media.head(mediaKey(row.id, ver.number, path));
        if (!object) return void rejected.push({ path, reason: "missing" });
        if (object.size !== file.size) return void rejected.push({ path, reason: "size_mismatch" });
        confirmed.push(path);
      }),
    );
  }
  for (let i = 0; i < confirmed.length; i += 500) {
    await deps.db
      .update(uploadFile)
      .set({ uploadedAt: deps.now() })
      .where(and(eq(uploadFile.versionId, ver.id), inArray(uploadFile.path, confirmed.slice(i, i + 500))));
  }
  const state = await refreshVersion(deps, row, ver);
  return { ...state, rejected: rejected.sort((a, b) => a.path.localeCompare(b.path)) };
}

/**
 * Marks renditions whose files are all in as ready, the version as ready when
 * every file is in, and makes the version active once its 1080p (or largest
 * ≤ 1080p) rendition is ready. Activation retires older versions.
 */
export async function refreshVersion(deps: Deps, row: Video, ver: Version): Promise<Omit<CompleteJson, "rejected">> {
  const now = deps.now();
  const counts = await deps.db
    .select({
      rendition: uploadFile.rendition,
      total: sql<number>`count(*)`.mapWith(Number),
      missing: sql<number>`count(*) filter (where ${uploadFile.uploadedAt} is null)`.mapWith(Number),
    })
    .from(uploadFile)
    .where(eq(uploadFile.versionId, ver.id))
    .groupBy(uploadFile.rendition);
  const missingBy = new Map(counts.map((c) => [c.rendition, c.missing]));
  const total = counts.reduce((sum, c) => sum + c.total, 0);
  const missing = counts.reduce((sum, c) => sum + c.missing, 0);

  const renditions = await deps.db
    .select()
    .from(rendition)
    .where(eq(rendition.versionId, ver.id))
    .orderBy(asc(rendition.name));
  const nowReady = renditions.filter((r) => !r.ready && (missingBy.get(r.name) ?? 0) === 0).map((r) => r.name);
  if (nowReady.length > 0) {
    await deps.db
      .update(rendition)
      .set({ ready: true })
      .where(and(eq(rendition.versionId, ver.id), inArray(rendition.name, nowReady)));
  }
  const ready = (r: Rendition) => r.ready || nowReady.includes(r.name);

  let status = ver.status;
  if (status === "uploading" && missing === 0) {
    status = "ready";
    await deps.db.update(version).set({ status, readyAt: now }).where(and(eq(version.id, ver.id), eq(version.status, "uploading")));
  }

  const [current] = await deps.db.select({ activeVersion: video.activeVersion }).from(video).where(eq(video.id, row.id));
  let activeVersion = current?.activeVersion ?? null;
  const target = targetRendition(renditions);
  if (status !== "retired" && target && ready(target) && (activeVersion === null || activeVersion < ver.number)) {
    // Only ever moves forward, even if two versions finish at once.
    await deps.db
      .update(video)
      .set({ activeVersion: ver.number, updatedAt: now })
      .where(and(eq(video.id, row.id), or(isNull(video.activeVersion), lt(video.activeVersion, ver.number))));
    activeVersion = ver.number;
    await deps.db
      .update(version)
      .set({ status: "retired", retiredAt: now })
      .where(and(eq(version.videoId, row.id), lt(version.number, ver.number), ne(version.status, "retired")));
  } else if (activeVersion !== null && activeVersion > ver.number && status !== "retired") {
    // A newer version became active first; this one will never be shown.
    status = "retired";
    await deps.db.update(version).set({ status, retiredAt: now }).where(eq(version.id, ver.id));
  }

  return {
    version: ver.number,
    status,
    active: activeVersion === ver.number,
    renditions: renditions.map((r) => ({ name: r.name, ready: ready(r) })),
    uploaded: total - missing,
    total,
  };
}

/** Deletes the files of versions retired more than an hour ago. Small batches; called often. */
export async function sweepRetiredVersions(deps: Deps, limit = 5): Promise<number> {
  const cutoff = new Date(deps.now().getTime() - RETIRED_GRACE_MS);
  const stale = await deps.db
    .select()
    .from(version)
    .where(and(eq(version.status, "retired"), isNull(version.purgedAt), lt(version.retiredAt, cutoff)))
    .limit(limit);
  for (const ver of stale) {
    await deletePrefix(deps.media, versionPrefix(ver.videoId, ver.number));
    await deps.db.delete(uploadFile).where(eq(uploadFile.versionId, ver.id));
    await deps.db.delete(rendition).where(eq(rendition.versionId, ver.id));
    await deps.db.update(version).set({ purgedAt: deps.now() }).where(eq(version.id, ver.id));
  }
  return stale.length;
}

/** Renditions of a video's live versions, with the version number. */
export async function liveRenditions(deps: Deps, videoId: string) {
  return deps.db
    .select({ versionId: version.id, number: version.number, rendition })
    .from(rendition)
    .innerJoin(version, eq(rendition.versionId, version.id))
    .where(and(eq(version.videoId, videoId), isNull(version.purgedAt)));
}

/** "Drop 4K" (WEB-2): deletes every version's 2160p-or-larger rendition, files and rows. */
export async function dropLargeRenditions(deps: Deps, row: Video, minShortSide = 2160): Promise<string[]> {
  const all = await liveRenditions(deps, row.id);
  const big = all.filter((r) => shortSide(r.rendition) >= minShortSide);
  const dropped = new Set<string>();
  for (const item of big) {
    const others = all.filter((r) => r.versionId === item.versionId && shortSide(r.rendition) < minShortSide);
    if (others.length === 0) continue; // Never leave a version with nothing to play.
    const files = await deps.db
      .select({ path: uploadFile.path })
      .from(uploadFile)
      .where(and(eq(uploadFile.versionId, item.versionId), eq(uploadFile.rendition, item.rendition.name)));
    await deleteKeys(deps.media, files.map((f) => mediaKey(row.id, item.number, f.path)));
    await deps.db
      .delete(uploadFile)
      .where(and(eq(uploadFile.versionId, item.versionId), eq(uploadFile.rendition, item.rendition.name)));
    await deps.db
      .delete(rendition)
      .where(and(eq(rendition.versionId, item.versionId), eq(rendition.name, item.rendition.name)));
    dropped.add(item.rendition.name);
  }
  return [...dropped].sort();
}
