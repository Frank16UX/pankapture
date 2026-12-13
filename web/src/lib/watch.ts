// The viewer side of /v/<slug> (WEB-3, WEB-5, WEB-6): access, personal links,
// passwords, the media cookie and comments.
import { and, eq, inArray, isNotNull } from "drizzle-orm";
import { z } from "zod";
import { decideAccess, isPublicLink, type AccessDecision } from "./access";
import { ApiError, errorResponse, iso, parseOrThrow, readJson } from "./api/http";
import { ownerFromHeaders, type Owner } from "./auth";
import { CommentError, deleteComment, listVideoComments, MAX_COMMENT_LENGTH, MAX_NAME_LENGTH, postComment } from "./comments";
import {
  cookiesAreSecure,
  issueMediaClaims,
  issueViewerClaims,
  MEDIA_COOKIE_SECONDS,
  mediaCookieName,
  parseCookies,
  readViewerClaims,
  serializeCookie,
  viewerCookieName,
  type ViewerClaims,
} from "./cookies";
import { randomBytes, toBase64Url } from "./crypto";
import { uploadFile, version, type Comment, type Invite, type Video } from "./db/schema";
import type { Deps } from "./deps";
import { findInviteByToken, findLiveInvite } from "./invites";
import { streamObject } from "./media/gate";
import { mediaKey } from "./media/store";
import { passwordFingerprint, verifyVideoPassword } from "./password";
import { addressKey, hit, LIMITS } from "./ratelimit";
import { findVideoBySlug } from "./videos";

/** Fixed file names inside a version (SHARING.md §8 R2 layout). */
export const THUMBNAILS_PATH = "previews/thumbnails.vtt";
export const TRANSCRIPT_PATH = "transcript.json";
export const DOWNLOAD_PATH = "download.mp4";

export interface WatchState {
  video: Video;
  owner: Owner | null;
  viewer: ViewerClaims | null;
  invite: Invite | null;
  decision: AccessDecision;
}

function newViewerId(): string {
  return toBase64Url(randomBytes(12));
}

export async function loadWatchState(deps: Deps, row: Video, headers: Headers): Promise<WatchState> {
  const cookies = parseCookies(headers.get("cookie"));
  const hasSession = [...cookies.keys()].some((name) => name.endsWith("session_token"));
  const signedIn = hasSession ? await ownerFromHeaders(deps.auth, headers) : null;
  const owner = signedIn && signedIn.id === row.ownerId ? signedIn : null;
  const viewer = await readViewerClaims(deps.config.mediaSecret, cookies.get(viewerCookieName(row.id)), row.id);
  const invite = viewer?.i ? await findLiveInvite(deps.db, row.id, viewer.i) : null;
  const decision = decideAccess({
    video: row,
    isOwner: owner !== null,
    viewer,
    inviteValid: invite !== null,
    passwordFingerprint: row.passwordHash ? await passwordFingerprint(row.passwordHash) : null,
    now: deps.now(),
  });
  return { video: row, owner, viewer, invite, decision };
}

function redirect(location: string, cookies: string[] = []): Response {
  const headers = new Headers({ Location: location, "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" });
  for (const cookie of cookies) headers.append("Set-Cookie", cookie);
  return new Response(null, { status: 303, headers });
}

function jsonWithCookies(body: unknown, status: number, cookies: string[]): Response {
  const headers = new Headers({ "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" });
  for (const cookie of cookies) headers.append("Set-Cookie", cookie);
  return new Response(JSON.stringify(body), { status, headers });
}

/** Browser requests that change state must come from this site. */
function assertSameOrigin(request: Request, deps: Deps): void {
  const origin = request.headers.get("origin");
  if (origin && origin !== new URL(request.url).origin && origin !== deps.origin) {
    throw new ApiError(403, "cross_origin", "Requests from other sites aren't accepted.");
  }
}

async function viewerCookie(deps: Deps, request: Request, claims: ViewerClaims): Promise<string> {
  return serializeCookie(viewerCookieName(claims.v), await issueViewerClaims(deps.config.mediaSecret, claims), {
    path: "/",
    secure: cookiesAreSecure(new URL(request.url)),
  });
}

async function requireWatch(deps: Deps, request: Request, slug: string): Promise<WatchState> {
  const row = await findVideoBySlug(deps.db, slug);
  if (!row) throw new ApiError(404, "not_found", "No video at this address.");
  const state = await loadWatchState(deps, row, request.headers);
  if (!state.decision.ok) throw new ApiError(403, state.decision.reason, "You can't watch this video.");
  return state;
}

async function handled(work: () => Promise<Response>): Promise<Response> {
  try {
    return await work();
  } catch (error) {
    if (error instanceof ApiError) return errorResponse(error);
    console.error("watch error", error);
    return errorResponse(new ApiError(500, "internal", "Something went wrong on the server."));
  }
}

// ---------------------------------------------------------------------------

/** GET /v/<slug>?k=<token> (rewritten here by the middleware): remember the invite, then drop the token from the address. */
export async function handleEnter(request: Request, deps: Deps, slug: string): Promise<Response> {
  const row = await findVideoBySlug(deps.db, slug);
  if (!row) return redirect(`/v/${encodeURIComponent(slug)}`);
  const token = new URL(request.url).searchParams.get("k") ?? "";
  const found = await findInviteByToken(deps.db, row.id, token);
  if (!found) return redirect(`/v/${slug}?invite=invalid`);
  const existing = await readViewerClaims(
    deps.config.mediaSecret,
    parseCookies(request.headers.get("cookie")).get(viewerCookieName(row.id)),
    row.id,
  );
  const claims: ViewerClaims = {
    v: row.id,
    w: existing?.w ?? newViewerId(),
    i: found.id,
    n: found.name,
    ...(existing?.p ? { p: existing.p } : {}),
  };
  return redirect(`/v/${slug}`, [await viewerCookie(deps, request, claims)]);
}

/** POST /v/<slug>/unlock (a plain form): check the video's password, rate-limited per address. */
export async function handleUnlock(request: Request, deps: Deps, slug: string): Promise<Response> {
  const row = await findVideoBySlug(deps.db, slug);
  if (!row) return redirect(`/v/${encodeURIComponent(slug)}`);
  try {
    assertSameOrigin(request, deps);
  } catch {
    return redirect(`/v/${slug}`);
  }
  if (!row.passwordHash) return redirect(`/v/${slug}`);
  const key = `${row.id}:${await addressKey(deps.config.mediaSecret, request.headers)}`;
  const limit = await hit(deps.db, LIMITS.password, key, deps.now());
  if (!limit.allowed) return redirect(`/v/${slug}?error=limit`);
  let password = "";
  try {
    password = String((await request.formData()).get("password") ?? "").slice(0, 256);
  } catch {
    return redirect(`/v/${slug}?error=password`);
  }
  if (!password || !(await verifyVideoPassword(password, row.passwordHash))) return redirect(`/v/${slug}?error=password`);
  const existing = await readViewerClaims(
    deps.config.mediaSecret,
    parseCookies(request.headers.get("cookie")).get(viewerCookieName(row.id)),
    row.id,
  );
  const claims: ViewerClaims = { ...(existing ?? { v: row.id, w: newViewerId() }), p: await passwordFingerprint(row.passwordHash) };
  return redirect(`/v/${slug}`, [await viewerCookie(deps, request, claims)]);
}

const SessionRequest = z.strictObject({ version: z.int().min(1).optional() });

/** POST /api/watch/<slug>/session: after the access check, the media cookie for the active version (4 hours, renewed while the page is open). */
export function handleSession(request: Request, deps: Deps, slug: string): Promise<Response> {
  return handled(async () => {
    assertSameOrigin(request, deps);
    const state = await requireWatch(deps, request, slug);
    const { video: row } = state;
    if (row.activeVersion === null) throw new ApiError(409, "processing", "The video is still processing.");
    // A page that is playing an older version keeps it while that version's
    // files still exist, so a renewal never cuts playback off mid-stream.
    let number = row.activeVersion;
    const wanted = request.headers.get("content-type")?.startsWith("application/json")
      ? (await readJson(request, SessionRequest)).version
      : undefined;
    if (wanted !== undefined && wanted !== number) {
      const [ver] = await deps.db
        .select({ status: version.status, purgedAt: version.purgedAt })
        .from(version)
        .where(and(eq(version.videoId, row.id), eq(version.number, wanted)));
      if (ver && ver.status !== "uploading" && ver.purgedAt === null) number = wanted;
    }
    const asOwner = state.decision.ok && state.decision.asOwner;
    const cookies: string[] = [];
    let viewerId = asOwner ? "owner" : state.viewer?.w;
    if (!viewerId) {
      viewerId = newViewerId();
      cookies.push(await viewerCookie(deps, request, { v: row.id, w: viewerId }));
    }
    const expires = new Date(deps.now().getTime() + MEDIA_COOKIE_SECONDS * 1000);
    const value = await issueMediaClaims(deps.config.mediaSecret, {
      v: row.id,
      n: number,
      e: Math.floor(expires.getTime() / 1000),
      w: viewerId,
    });
    cookies.push(
      serializeCookie(mediaCookieName(row.id), value, {
        path: `/m/${row.id}/`,
        maxAge: MEDIA_COOKIE_SECONDS,
        secure: cookiesAreSecure(new URL(request.url)),
      }),
    );
    return jsonWithCookies(
      {
        version: number,
        activeVersion: row.activeVersion,
        base: `/m/${row.id}/${number}/`,
        expiresAt: iso(expires),
        renewInSeconds: 60 * 60,
      },
      200,
      cookies,
    );
  });
}

export interface ViewerComment {
  id: string;
  parentId: string | null;
  authorName: string;
  isOwner: boolean;
  invited: boolean;
  time: number;
  body: string;
  version: number;
  createdAt: string;
  mine: boolean;
}

export function viewerCommentJson(row: Comment, viewerId: string | null): ViewerComment {
  return {
    id: row.id,
    parentId: row.parentId,
    authorName: row.authorName,
    isOwner: row.isOwner,
    invited: row.inviteId !== null,
    time: row.time,
    body: row.body,
    version: row.version,
    createdAt: iso(row.createdAt),
    mine: viewerId !== null && row.viewerId === viewerId,
  };
}

export function handleCommentsGet(request: Request, deps: Deps, slug: string): Promise<Response> {
  return handled(async () => {
    const state = await requireWatch(deps, request, slug);
    const viewerId = state.owner ? "owner" : (state.viewer?.w ?? null);
    const rows = await listVideoComments(deps.db, state.video.id);
    return jsonWithCookies(
      { comments: rows.map((r) => viewerCommentJson(r, viewerId)), activeVersion: state.video.activeVersion },
      200,
      [],
    );
  });
}

const ViewerCommentRequest = z.strictObject({
  name: z.string().trim().max(MAX_NAME_LENGTH).default(""),
  body: z.string().max(MAX_COMMENT_LENGTH * 2),
  time: z.number().min(0).max(86_400),
  parentId: z.uuid().nullable().default(null),
});

export function handleCommentsPost(request: Request, deps: Deps, slug: string): Promise<Response> {
  return handled(async () => {
    assertSameOrigin(request, deps);
    const state = await requireWatch(deps, request, slug);
    const { video: row } = state;
    if (!row.allowComments) throw new ApiError(403, "comments_closed", "Comments are off for this video.");
    if (row.activeVersion === null) throw new ApiError(409, "processing", "The video is still processing.");
    const body = await readJson(request, ViewerCommentRequest);
    const cookies: string[] = [];
    let viewerId: string | null = null;
    if (!state.owner) {
      viewerId = state.viewer?.w ?? newViewerId();
      if (!state.viewer) cookies.push(await viewerCookie(deps, request, { v: row.id, w: viewerId }));
      const now = deps.now();
      const address = await addressKey(deps.config.mediaSecret, request.headers);
      const [byViewer, byAddress] = await Promise.all([
        hit(deps.db, LIMITS.commentViewer, `${row.id}:${viewerId}`, now),
        hit(deps.db, LIMITS.commentAddress, `${row.id}:${address}`, now),
      ]);
      if (!byViewer.allowed || !byAddress.allowed) {
        throw new ApiError(429, "rate_limited", "That's a lot of comments. Try again in a while.", undefined, {
          "Retry-After": String(Math.max(byViewer.retryAfter, byAddress.retryAfter)),
        });
      }
    }
    const authorName = state.owner?.name ?? state.invite?.name ?? body.name;
    if (!authorName.trim()) throw new ApiError(400, "name_required", "Add your name to comment.");
    try {
      const created = await postComment(deps.db, {
        video: row,
        version: row.activeVersion,
        parentId: body.parentId,
        authorName,
        body: body.body,
        time: body.time,
        inviteId: state.invite?.id ?? null,
        isOwner: state.owner !== null,
        viewerId: state.owner ? "owner" : viewerId,
        now: deps.now(),
      });
      return jsonWithCookies({ comment: viewerCommentJson(created, state.owner ? "owner" : viewerId) }, 201, cookies);
    } catch (error) {
      if (error instanceof CommentError) throw new ApiError(400, error.code, error.message);
      throw error;
    }
  });
}

/** DELETE /api/watch/<slug>/comments/<id>: the owner can delete any comment. */
export function handleCommentDelete(request: Request, deps: Deps, slug: string, commentId: string): Promise<Response> {
  return handled(async () => {
    assertSameOrigin(request, deps);
    const row = await findVideoBySlug(deps.db, slug);
    if (!row) throw new ApiError(404, "not_found", "No video at this address.");
    const owner = await ownerFromHeaders(deps.auth, request.headers);
    if (!owner || owner.id !== row.ownerId) throw new ApiError(403, "forbidden", "Only the owner can delete comments.");
    parseOrThrow(z.uuid(), commentId);
    const deleted = await deleteComment(deps.db, row.id, commentId, deps.now());
    if (!deleted) throw new ApiError(404, "not_found", "No such comment.");
    return new Response(null, { status: 204 });
  });
}

export interface WatchExtras {
  chapters: { start: number; title: string; description: string }[];
  captions: { language: string; label: string }[];
  thumbnails: boolean;
  transcript: boolean;
  download: boolean;
}

/** What the active version offers beyond the video itself. */
export async function watchExtras(deps: Deps, row: Video): Promise<WatchExtras> {
  const none: WatchExtras = { chapters: [], captions: [], thumbnails: false, transcript: false, download: false };
  if (row.activeVersion === null) return none;
  const [ver] = await deps.db
    .select()
    .from(version)
    .where(and(eq(version.videoId, row.id), eq(version.number, row.activeVersion)));
  if (!ver) return none;
  const files = await deps.db
    .select({ path: uploadFile.path })
    .from(uploadFile)
    .where(
      and(
        eq(uploadFile.versionId, ver.id),
        isNotNull(uploadFile.uploadedAt),
        inArray(uploadFile.path, [THUMBNAILS_PATH, TRANSCRIPT_PATH, DOWNLOAD_PATH, ...ver.captions.map((c) => c.path)]),
      ),
    );
  const have = new Set(files.map((f) => f.path));
  return {
    chapters: ver.chapters,
    captions: ver.captions.filter((c) => have.has(c.path)).map((c) => ({ language: c.language, label: c.label })),
    thumbnails: have.has(THUMBNAILS_PATH),
    transcript: have.has(TRANSCRIPT_PATH),
    download: row.allowDownload && have.has(DOWNLOAD_PATH),
  };
}

/**
 * GET /v/<slug>/cover: the cover image. Public for videos anyone with the link
 * can watch (link previews, WEB-8); otherwise only after the access check.
 */
export async function handleCover(request: Request, deps: Deps, slug: string): Promise<Response> {
  const row = await findVideoBySlug(deps.db, slug);
  if (!row || row.activeVersion === null) return new Response("Not found.", { status: 404 });
  const isPublic = isPublicLink(row, deps.now());
  if (!isPublic) {
    const state = await loadWatchState(deps, row, request.headers);
    if (!state.decision.ok) return new Response("Forbidden.", { status: 403 });
  }
  return streamObject(deps.media, mediaKey(row.id, row.activeVersion, "cover.jpg"), request, {
    "Content-Type": "image/jpeg",
    "Cache-Control": isPublic ? "public, max-age=300" : "private, max-age=300",
  });
}
