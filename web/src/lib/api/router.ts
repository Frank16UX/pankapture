// /api/v1 for the owner's Mac app (SHARING.md §6). Authenticated with a device
// token: `Authorization: Bearer pkd_…`. One router so the whole contract is
// in one place and the tests can drive it without a server.
import { and, eq, isNull } from "drizzle-orm";
import { verifyOwnerCredentials } from "../auth";
import {
  COMMENT_SETTLE_MS,
  commentJson,
  commentPage,
  listOwnerComments,
  listVideoComments,
  OWNER_COMMENT_LIMIT,
  VIDEO_COMMENT_LIMIT,
} from "../comments";
import { randomBytes, randomId, sha256Hex, toBase64Url } from "../crypto";
import { device, type Device, type Video } from "../db/schema";
import type { Deps } from "../deps";
import { createInvite, inviteJson, revokeInvite } from "../invites";
import { addressKey, hit, LIMITS, pruneRateLimits } from "../ratelimit";
import {
  completeUploads,
  filesByPath,
  findVersion,
  openVersion,
  refreshVersion,
  signUploads,
  sweepRetiredVersions,
} from "../versions";
import { createVideo, deleteVideo, findOwnedVideo, updateVideo, versionsOf, videoJson } from "../videos";
import {
  CompleteRequest,
  DeviceCreateRequest,
  InviteCreateRequest,
  ManifestRequest,
  PathsRequest,
  UPLOAD_BATCH,
  VideoCreateRequest,
  VideoPatchRequest,
} from "./contract";
import { ApiError, errorResponse, iso, json, noContent, readJson } from "./http";

interface Context {
  request: Request;
  url: URL;
  deps: Deps;
  params: Record<string, string>;
}

type Handler = (ctx: Context) => Promise<Response>;

const TOKEN_PATTERN = /^Bearer (pkd_[A-Za-z0-9_-]{43})$/;

export function newDeviceToken(): string {
  return `pkd_${toBase64Url(randomBytes(32))}`;
}

async function requireDevice(ctx: Context): Promise<Device> {
  const match = TOKEN_PATTERN.exec(ctx.request.headers.get("authorization") ?? "");
  if (!match) {
    throw new ApiError(401, "unauthorized", "Sign in from the app first (missing or malformed device token).", undefined, {
      "WWW-Authenticate": 'Bearer realm="pankapture"',
    });
  }
  const [row] = await ctx.deps.db
    .select()
    .from(device)
    .where(and(eq(device.tokenHash, await sha256Hex(match[1]!)), isNull(device.revokedAt)));
  if (!row) {
    throw new ApiError(401, "unauthorized", "This device was signed out. Sign in again from the app.", undefined, {
      "WWW-Authenticate": 'Bearer realm="pankapture", error="invalid_token"',
    });
  }
  const now = ctx.deps.now();
  if (!row.lastUsedAt || now.getTime() - row.lastUsedAt.getTime() > 5 * 60 * 1000) {
    ctx.deps.waitUntil(ctx.deps.db.update(device).set({ lastUsedAt: now }).where(eq(device.id, row.id)));
  }
  return row;
}

async function requireVideo(ctx: Context, owner: Device): Promise<Video> {
  const row = await findOwnedVideo(ctx.deps.db, owner.userId, ctx.params.id!);
  if (!row) throw new ApiError(404, "not_found", "No video with that ID.");
  return row;
}

function versionNumber(ctx: Context): number {
  const n = Number(ctx.params.v);
  if (!Number.isSafeInteger(n) || n < 1) throw new ApiError(404, "not_found", "No version with that number.");
  return n;
}

function sinceParam(url: URL): Date | undefined {
  const since = url.searchParams.get("since");
  if (!since) return undefined;
  const date = new Date(since);
  if (Number.isNaN(date.getTime())) throw new ApiError(400, "invalid_request", "`since` must be an ISO 8601 date.");
  return date;
}

/** `serverTime` for comment polls: a little behind now (see COMMENT_SETTLE_MS). */
function settledTime(deps: Deps): Date {
  return new Date(deps.now().getTime() - COMMENT_SETTLE_MS);
}

/** Background upkeep, run while the app checks for comments (SH-7: every 15 minutes). */
function upkeep(deps: Deps) {
  deps.waitUntil(
    (async () => {
      await sweepRetiredVersions(deps);
      await pruneRateLimits(deps.db, deps.now());
    })().catch((error: unknown) => console.error("upkeep failed", error)),
  );
}

// ---------------------------------------------------------------------------

const createDevice: Handler = async (ctx) => {
  const body = await readJson(ctx.request, DeviceCreateRequest);
  const key = await addressKey(ctx.deps.config.mediaSecret, ctx.request.headers);
  const limit = await hit(ctx.deps.db, LIMITS.deviceSignIn, key, ctx.deps.now());
  if (!limit.allowed) {
    throw new ApiError(429, "rate_limited", "Too many sign-in attempts. Try again later.", undefined, {
      "Retry-After": String(limit.retryAfter),
    });
  }
  const owner = await verifyOwnerCredentials(ctx.deps.auth, ctx.deps.db, body.email, body.password);
  if (!owner) throw new ApiError(401, "invalid_credentials", "The email or password is wrong.");
  const token = newDeviceToken();
  const [created] = await ctx.deps.db
    .insert(device)
    .values({ id: randomId(), userId: owner.id, name: body.deviceName, tokenHash: await sha256Hex(token) })
    .returning();
  return json({ device: { id: created!.id, name: created!.name, createdAt: iso(created!.createdAt) }, token }, 201);
};

const revokeCurrentDevice: Handler = async (ctx) => {
  const current = await requireDevice(ctx);
  await ctx.deps.db.update(device).set({ revokedAt: ctx.deps.now() }).where(eq(device.id, current.id));
  return noContent();
};

const createVideoRoute: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  const body = await readJson(ctx.request, VideoCreateRequest);
  const row = await createVideo(ctx.deps, owner.userId, body);
  return json({ video: videoJson(row, [], ctx.deps.origin) }, 201);
};

const patchVideo: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  const row = await requireVideo(ctx, owner);
  const body = await readJson(ctx.request, VideoPatchRequest);
  const updated = await updateVideo(ctx.deps, row, body);
  return json({ video: videoJson(updated, await versionsOf(ctx.deps.db, row.id), ctx.deps.origin) });
};

const deleteVideoRoute: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  await deleteVideo(ctx.deps, await requireVideo(ctx, owner));
  return noContent();
};

const createVersion: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  const row = await requireVideo(ctx, owner);
  const manifest = await readJson(ctx.request, ManifestRequest);
  const ver = await openVersion(ctx.deps, row, manifest);
  // The first batch follows the manifest's order: the app lists files in the order it uploads them.
  const uploads = await signUploads(ctx.deps, row, ver, manifest.files.slice(0, UPLOAD_BATCH));
  upkeep(ctx.deps);
  return json({ version: ver.number, status: ver.status, uploads, remaining: Math.max(0, manifest.files.length - UPLOAD_BATCH) }, 201);
};

const moreUploads: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  const row = await requireVideo(ctx, owner);
  const ver = await findVersion(ctx.deps, row.id, versionNumber(ctx));
  if (!ver) throw new ApiError(404, "not_found", "No version with that number.");
  if (ver.status !== "uploading") {
    throw new ApiError(409, "version_closed", `Version ${ver.number} is ${ver.status}; its files can't change. Share again to make a new version.`);
  }
  const { paths } = await readJson(ctx.request, PathsRequest);
  const files = await filesByPath(ctx.deps, ver, paths);
  const unknown = paths.filter((p) => !files.has(p));
  if (unknown.length > 0) {
    throw new ApiError(
      400,
      "unknown_path",
      "Some paths aren't in this version's manifest.",
      unknown.slice(0, 50).map((path) => ({ path, message: "Not in the manifest." })),
    );
  }
  const uploads = await signUploads(ctx.deps, row, ver, [...files.values()]);
  return json({ uploads });
};

const completeRoute: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  const row = await requireVideo(ctx, owner);
  const ver = await findVersion(ctx.deps, row.id, versionNumber(ctx));
  if (!ver) throw new ApiError(404, "not_found", "No version with that number.");
  const { paths } = await readJson(ctx.request, CompleteRequest);
  if (ver.status === "retired") {
    throw new ApiError(409, "version_closed", `Version ${ver.number} was replaced by a newer one.`);
  }
  if (ver.status === "ready") {
    // Complete versions are immutable; answering again lets a client retry safely.
    return json({ ...(await refreshVersion(ctx.deps, row, ver)), rejected: [] });
  }
  return json(await completeUploads(ctx.deps, row, ver, paths));
};

const createInviteRoute: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  const row = await requireVideo(ctx, owner);
  const body = await readJson(ctx.request, InviteCreateRequest);
  const { invite } = await createInvite(ctx.deps.db, ctx.deps.config.mediaSecret, row, body);
  return json({ invite: await inviteJson(ctx.deps.config.mediaSecret, ctx.deps.origin, row, invite) }, 201);
};

const revokeInviteRoute: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  const row = await requireVideo(ctx, owner);
  const revoked = await revokeInvite(ctx.deps.db, row.id, ctx.params.invite!, ctx.deps.now());
  if (!revoked) throw new ApiError(404, "not_found", "No active invite with that ID.");
  return noContent();
};

const videoComments: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  const row = await requireVideo(ctx, owner);
  const serverTime = settledTime(ctx.deps);
  const found = await listVideoComments(ctx.deps.db, row.id, { since: sinceParam(ctx.url), until: serverTime });
  const page = commentPage(found, VIDEO_COMMENT_LIMIT, serverTime);
  return json({ comments: page.rows.map(commentJson), serverTime: iso(page.cursor) });
};

const allComments: Handler = async (ctx) => {
  const owner = await requireDevice(ctx);
  const serverTime = settledTime(ctx.deps);
  const found = await listOwnerComments(ctx.deps.db, owner.userId, { since: sinceParam(ctx.url), until: serverTime });
  const page = commentPage(found, OWNER_COMMENT_LIMIT, serverTime);
  upkeep(ctx.deps);
  return json({ comments: page.rows.map(commentJson), serverTime: iso(page.cursor) });
};

// ---------------------------------------------------------------------------

const ROUTES: [method: string, pattern: string, handler: Handler][] = [
  ["POST", "devices", createDevice],
  ["DELETE", "devices/current", revokeCurrentDevice],
  ["POST", "videos", createVideoRoute],
  ["PATCH", "videos/:id", patchVideo],
  ["DELETE", "videos/:id", deleteVideoRoute],
  ["POST", "videos/:id/versions", createVersion],
  ["POST", "videos/:id/versions/:v/uploads", moreUploads],
  ["POST", "videos/:id/versions/:v/complete", completeRoute],
  ["POST", "videos/:id/invites", createInviteRoute],
  ["DELETE", "videos/:id/invites/:invite", revokeInviteRoute],
  ["GET", "videos/:id/comments", videoComments],
  ["GET", "comments", allComments],
];

function match(pattern: string, segments: string[]): Record<string, string> | null {
  const parts = pattern.split("/");
  if (parts.length !== segments.length) return null;
  const params: Record<string, string> = {};
  for (let i = 0; i < parts.length; i++) {
    const part = parts[i]!;
    if (part.startsWith(":")) params[part.slice(1)] = segments[i]!;
    else if (part !== segments[i]) return null;
  }
  return params;
}

export async function handleApiRequest(request: Request, deps: Deps): Promise<Response> {
  const url = new URL(request.url);
  const prefix = "/api/v1/";
  const rest = url.pathname.startsWith(prefix) ? url.pathname.slice(prefix.length).replace(/\/$/, "") : "";
  const segments = rest.split("/").map((s) => {
    try {
      return decodeURIComponent(s);
    } catch {
      return s;
    }
  });
  const allowed: string[] = [];
  try {
    for (const [method, pattern, handler] of ROUTES) {
      const params = match(pattern, segments);
      if (!params) continue;
      if (method !== request.method) {
        allowed.push(method);
        continue;
      }
      return await handler({ request, url, deps, params });
    }
    if (allowed.length > 0) {
      throw new ApiError(405, "method_not_allowed", `Use ${allowed.join(" or ")}.`, undefined, { Allow: allowed.join(", ") });
    }
    throw new ApiError(404, "not_found", "No such API route.");
  } catch (error) {
    if (error instanceof ApiError) return errorResponse(error);
    console.error("API error", request.method, url.pathname, error);
    return errorResponse(new ApiError(500, "internal", "Something went wrong on the server."));
  }
}
