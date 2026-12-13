// The shared API fixtures (test/fixtures/api) must match the schemas and what
// the server really sends. Live responses come from driving the real router
// with the fixtures' own requests.
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import type { z } from "zod";
import {
  CommentsResponse,
  CompleteRequest,
  CompleteResponse,
  DeviceCreateRequest,
  DeviceCreateResponse,
  ErrorResponse,
  InviteCreateRequest,
  InviteResponse,
  ManifestRequest,
  PathsRequest,
  UploadsResponse,
  VersionCreateResponse,
  VideoCreateRequest,
  VideoPatchRequest,
  VideoResponse,
} from "@/lib/api/contract";
import { createOwner } from "@/lib/auth";
import { postComment } from "@/lib/comments";
import { video } from "@/lib/db/schema";
import { eq } from "drizzle-orm";
import { call, OWNER, put, testEnv, type TestEnv } from "./helpers";

const DIR = fileURLToPath(new URL("./fixtures/api/", import.meta.url));
const load = (file: string): unknown => JSON.parse(readFileSync(join(DIR, file), "utf8"));

const SCHEMAS: Record<string, { request?: z.ZodType; response: z.ZodType }> = {
  "devices.create": { request: DeviceCreateRequest, response: DeviceCreateResponse },
  "videos.create": { request: VideoCreateRequest, response: VideoResponse },
  "videos.update": { request: VideoPatchRequest, response: VideoResponse },
  "versions.create": { request: ManifestRequest, response: VersionCreateResponse },
  "versions.uploads": { request: PathsRequest, response: UploadsResponse },
  "versions.complete": { request: CompleteRequest, response: CompleteResponse },
  "invites.create": { request: InviteCreateRequest, response: InviteResponse },
  "comments.video": { response: CommentsResponse },
  "comments.all": { response: CommentsResponse },
  "error.validation": { request: VideoCreateRequest, response: ErrorResponse },
  "error.unauthorized": { response: ErrorResponse },
};

/**
 * Differences in structure: missing or extra keys, or different JSON types.
 * A null on either side matches anything (the schemas check nullability), and
 * arrays compare their first elements.
 */
function shapeDiff(fixture: unknown, live: unknown, path = "$"): string[] {
  if (fixture === null || live === null) return [];
  if (Array.isArray(fixture) || Array.isArray(live)) {
    if (!Array.isArray(fixture) || !Array.isArray(live)) return [`${path}: array vs ${typeof live}`];
    return fixture.length && live.length ? shapeDiff(fixture[0], live[0], `${path}[0]`) : [];
  }
  if (typeof fixture === "object" && typeof live === "object") {
    const a = fixture as Record<string, unknown>;
    const b = live as Record<string, unknown>;
    const keys = new Set([...Object.keys(a), ...Object.keys(b)]);
    return [...keys].flatMap((key) => {
      if (!(key in a)) return [`${path}.${key}: only in the live response`];
      if (!(key in b)) return [`${path}.${key}: only in the fixture`];
      return shapeDiff(a[key], b[key], `${path}.${key}`);
    });
  }
  return typeof fixture === typeof live ? [] : [`${path}: ${typeof fixture} vs ${typeof live}`];
}

describe("fixture files", () => {
  it("are all known, valid JSON, and each name has a response", () => {
    const files = readdirSync(DIR).filter((f) => f.endsWith(".json"));
    for (const file of files) {
      const match = /^(.+)\.(request|response)\.json$/.exec(file);
      expect(match, file).not.toBeNull();
      expect(Object.keys(SCHEMAS), file).toContain(match![1]);
    }
    for (const name of Object.keys(SCHEMAS)) expect(files).toContain(`${name}.response.json`);
  });

  it.each(Object.entries(SCHEMAS))("%s matches the schemas", (name, schemas) => {
    const response = schemas.response.safeParse(load(`${name}.response.json`));
    expect(response.error?.issues ?? []).toEqual([]);
    if (schemas.request) {
      const request = schemas.request.safeParse(load(`${name}.request.json`));
      if (name.startsWith("error.")) expect(request.success).toBe(false);
      else expect(request.error?.issues ?? []).toEqual([]);
    }
  });
});

describe("fixtures against the live API", () => {
  let env: TestEnv;
  let token: string;
  let videoId: string;
  const live: Record<string, { status: number; body: unknown }> = {};

  beforeAll(async () => {
    env = await testEnv();
    await createOwner(env.deps.auth, env.deps.db, OWNER);
    const req = (name: string) => load(`${name}.request.json`);

    live["devices.create"] = await call(env, "POST", "devices", { body: req("devices.create") });
    token = (live["devices.create"].body as { token: string }).token;

    live["videos.create"] = await call(env, "POST", "videos", { token, body: req("videos.create") });
    videoId = (live["videos.create"].body as { video: { id: string } }).video.id;

    const manifest = req("versions.create") as z.infer<typeof ManifestRequest>;
    const created = await call<{ uploads: { path: string; url: string; headers: Record<string, string> }[] }>(
      env,
      "POST",
      `videos/${videoId}/versions`,
      { token, body: manifest },
    );
    live["versions.create"] = created;
    // Everything but the captions, so completion reports them missing, as the fixture shows.
    for (const upload of created.body.uploads) {
      if (upload.path === "captions/en.vtt") continue;
      const size = manifest.files.find((f) => f.path === upload.path)!.size;
      expect((await put(env, upload, new Uint8Array(size))).status).toBe(200);
    }
    live["versions.uploads"] = await call(env, "POST", `videos/${videoId}/versions/1/uploads`, { token, body: req("versions.uploads") });
    live["versions.complete"] = await call(env, "POST", `videos/${videoId}/versions/1/complete`, { token, body: req("versions.complete") });
    live["videos.update"] = await call(env, "PATCH", `videos/${videoId}`, { token, body: req("videos.update") });
    live["invites.create"] = await call(env, "POST", `videos/${videoId}/invites`, { token, body: req("invites.create") });

    const [row] = await env.deps.db.select().from(video).where(eq(video.id, videoId));
    const root = await postComment(env.deps.db, {
      video: row!,
      version: 1,
      parentId: null,
      authorName: "Dana",
      body: "Can we make this chart bigger?",
      time: 42.5,
      inviteId: null,
      isOwner: false,
      viewerId: "w1",
      now: env.clock.now,
    });
    await postComment(env.deps.db, {
      video: row!,
      version: 1,
      parentId: root.id,
      authorName: OWNER.name,
      body: "Yes, in the next version.",
      time: 0,
      inviteId: null,
      isOwner: true,
      viewerId: "owner",
      now: env.clock.now,
    });
    env.clock.now = new Date(env.clock.now.getTime() + 60_000);
    live["comments.video"] = await call(env, "GET", `videos/${videoId}/comments`, { token });
    live["comments.all"] = await call(env, "GET", "comments?since=2026-12-01T00:00:00Z", { token });

    live["error.validation"] = await call(env, "POST", "videos", { token, body: req("error.validation") });
    live["error.unauthorized"] = await call(env, "POST", "videos", { body: req("videos.create") });
  });
  afterAll(() => env.close());

  const STATUS: Record<string, number> = {
    "devices.create": 201,
    "videos.create": 201,
    "videos.update": 200,
    "versions.create": 201,
    "versions.uploads": 200,
    "versions.complete": 200,
    "invites.create": 201,
    "comments.video": 200,
    "comments.all": 200,
    "error.validation": 400,
    "error.unauthorized": 401,
  };

  it.each(Object.keys(SCHEMAS))("%s has the fixture's status and shape", (name) => {
    const reply = live[name]!;
    expect(reply.status).toBe(STATUS[name]);
    expect(SCHEMAS[name]!.response.safeParse(reply.body).error?.issues ?? []).toEqual([]);
    expect(shapeDiff(load(`${name}.response.json`), reply.body)).toEqual([]);
  });

  it("completes exactly as the fixture says", () => {
    expect(live["versions.complete"]!.body).toEqual(load("versions.complete.response.json"));
  });
});
