import { eq } from "drizzle-orm";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import {
  CommentsResponse,
  CompleteResponse,
  DeviceCreateResponse,
  ErrorResponse,
  InviteResponse,
  UploadsResponse,
  VersionCreateResponse,
  VideoResponse,
} from "@/lib/api/contract";
import { handleApiRequest } from "@/lib/api/router";
import { COMMENT_SETTLE_MS, postComment } from "@/lib/comments";
import { sha256Hex } from "@/lib/crypto";
import { device, invite, version, video } from "@/lib/db/schema";
import { mediaKey } from "@/lib/media/store";
import { dropLargeRenditions, RETIRED_GRACE_MS } from "@/lib/versions";
import {
  call,
  manifestFor,
  ORIGIN,
  OWNER,
  publishVideo,
  put,
  sampleFiles,
  signedInDevice,
  testEnv,
  type TestEnv,
} from "./helpers";

type Body = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

let env: TestEnv;
let token: string;

beforeAll(async () => {
  env = await testEnv();
  ({ token } = await signedInDevice(env));
});
afterAll(() => env.close());

const keysUnder = (prefix: string) => [...env.media.objects.keys()].filter((k) => k.startsWith(prefix));

async function newVideo(extra: Record<string, unknown> = {}) {
  const reply = await call<Body>(env, "POST", "videos", {
    token,
    body: { title: "Demo", duration: 12, width: 1920, height: 1080, ...extra },
  });
  expect(reply.status).toBe(201);
  return reply.body.video as { id: string; slug: string };
}

describe("devices", () => {
  it("refuses requests without a valid device token, in the shared error shape", async () => {
    const missing = await call(env, "POST", "videos", { body: {} });
    expect(missing.status).toBe(401);
    expect(missing.headers.get("Pankapture-Api-Version")).toBe("1");
    expect(missing.headers.get("WWW-Authenticate")).toContain("Bearer");
    expect(ErrorResponse.parse(missing.body).error.code).toBe("unauthorized");
    const unknown = await call(env, "POST", "videos", { token: `pkd_${"A".repeat(43)}`, body: {} });
    expect(unknown.status).toBe(401);
    expect(unknown.headers.get("WWW-Authenticate")).toContain("invalid_token");
  });

  it("returns the token once and stores only its hash", async () => {
    const reply = await call<Body>(env, "POST", "devices", {
      body: { email: OWNER.email, password: OWNER.password, deviceName: "Second Mac" },
      headers: { "cf-connecting-ip": "198.51.100.7" },
    });
    expect(reply.status).toBe(201);
    const body = DeviceCreateResponse.parse(reply.body);
    expect(body.token).toMatch(/^pkd_[A-Za-z0-9_-]{43}$/);
    const [row] = await env.deps.db.select().from(device).where(eq(device.id, body.device.id));
    expect(row!.tokenHash).toBe(await sha256Hex(body.token));
    expect(JSON.stringify(row)).not.toContain(body.token);
  });

  it("refuses a wrong password, and limits sign-ins per address", async () => {
    const headers = { "cf-connecting-ip": "203.0.113.50" };
    const attempt = () =>
      call(env, "POST", "devices", { body: { email: OWNER.email, password: "wrong password", deviceName: "x" }, headers });
    for (let i = 0; i < 10; i++) {
      const reply = await attempt();
      expect(reply.status).toBe(401);
      expect((reply.body as Body).error.code).toBe("invalid_credentials");
    }
    const limited = await attempt();
    expect(limited.status).toBe(429);
    expect(Number(limited.headers.get("Retry-After"))).toBeGreaterThan(0);
  });

  it("signs a device out", async () => {
    const reply = await call<Body>(env, "POST", "devices", {
      body: { email: OWNER.email, password: OWNER.password, deviceName: "Old Mac" },
      headers: { "cf-connecting-ip": "198.51.100.8" },
    });
    const old = reply.body.token as string;
    expect((await call(env, "DELETE", "devices/current", { token: old })).status).toBe(204);
    expect((await call(env, "POST", "videos", { token: old, body: {} })).status).toBe(401);
  });
});

describe("videos", () => {
  it("validates the body and lists every problem", async () => {
    const reply = await call<Body>(env, "POST", "videos", {
      token,
      body: { title: " ", duration: -1, width: 4, height: 1080, surprise: true },
    });
    expect(reply.status).toBe(400);
    const { error } = ErrorResponse.parse(reply.body);
    expect(error.code).toBe("invalid_request");
    const paths = error.issues!.map((i) => i.path);
    expect(paths).toEqual(expect.arrayContaining(["title", "duration", "width"]));
  });

  it("refuses bodies that aren't JSON", async () => {
    const response = await handleApiRequest(
      new Request(`${ORIGIN}/api/v1/videos`, {
        method: "POST",
        headers: { Authorization: `Bearer ${token}`, "Content-Type": "text/plain" },
        body: "{}",
      }),
      env.deps,
    );
    expect(response.status).toBe(415);
  });

  it("creates a video that is processing until a version is in", async () => {
    const reply = await call<Body>(env, "POST", "videos", {
      token,
      body: { title: "  Launch walkthrough ", duration: 95.5, width: 1920, height: 1080, password: "hunter22" },
    });
    expect(reply.status).toBe(201);
    const { video: created } = VideoResponse.parse(reply.body);
    expect(created).toMatchObject({
      title: "Launch walkthrough",
      status: "processing",
      activeVersion: null,
      latestVersion: null,
      hasPassword: true,
      access: "link",
      allowComments: true,
      allowDownload: false,
    });
    expect(created.slug).toMatch(/^[A-Za-z0-9]{10}$/);
    expect(created.url).toBe(`${ORIGIN}/v/${created.slug}`);
    expect(JSON.stringify(reply.body)).not.toContain("hunter22");
  });

  it("updates details, chapters and the password", async () => {
    const { id } = await publishVideo(env, token);
    const reply = await call<Body>(env, "PATCH", `videos/${id}`, {
      token,
      body: {
        title: "Renamed",
        summary: "What changed",
        access: "invited",
        password: "open sesame",
        expiresAt: "2027-01-01T00:00:00Z",
        allowDownload: true,
        chapters: [
          { start: 30, title: "Later" },
          { start: 0, title: "Intro", description: "Hello" },
        ],
      },
    });
    expect(reply.status).toBe(200);
    const { video: updated } = VideoResponse.parse(reply.body);
    expect(updated).toMatchObject({
      title: "Renamed",
      summary: "What changed",
      access: "invited",
      hasPassword: true,
      expiresAt: "2027-01-01T00:00:00.000Z",
      allowDownload: true,
      status: "ready",
      activeVersion: 1,
      latestVersion: 1,
    });
    expect(updated.chapters.map((c) => c.title)).toEqual(["Intro", "Later"]);

    const cleared = await call<Body>(env, "PATCH", `videos/${id}`, { token, body: { password: null, expiresAt: null } });
    expect(cleared.body.video).toMatchObject({ hasPassword: false, expiresAt: null });
    expect((await call(env, "PATCH", `videos/${id}`, { token, body: { slug: "x" } })).status).toBe(400);
    expect((await call(env, "PATCH", "videos/00000000-0000-4000-8000-000000000000", { token, body: {} })).status).toBe(404);
    expect((await call(env, "PATCH", "videos/not-a-uuid", { token, body: {} })).status).toBe(404);
  });

  it("deletes a video and every file it has", async () => {
    const { id } = await publishVideo(env, token);
    expect(keysUnder(`videos/${id}/`).length).toBeGreaterThan(0);
    expect((await call(env, "DELETE", `videos/${id}`, { token })).status).toBe(204);
    expect(keysUnder(`videos/${id}/`)).toEqual([]);
    expect(await env.deps.db.select().from(video).where(eq(video.id, id))).toEqual([]);
    expect((await call(env, "DELETE", `videos/${id}`, { token })).status).toBe(404);
  });
});

describe("versions", () => {
  it("refuses manifests with unsafe, duplicate, generated or orphaned paths", async () => {
    const { id } = await newVideo();
    const manifest = await manifestFor(sampleFiles());
    const bad = {
      ...manifest,
      files: [
        ...manifest.files,
        { path: "../escape.m4s", size: 1, sha256: "0".repeat(64) },
        { path: "cover.jpg", size: 1, sha256: "0".repeat(64) },
        { path: "master.m3u8", size: 1, sha256: "0".repeat(64) },
        { path: "480p/00001.m4s", size: 1, sha256: "0".repeat(64) },
      ],
    };
    const reply = await call<Body>(env, "POST", `videos/${id}/versions`, { token, body: bad });
    expect(reply.status).toBe(400);
    const messages = (reply.body.error.issues as { path: string; message: string }[]).map((i) => `${i.path}: ${i.message}`);
    expect(messages.some((m) => m.includes("No '.' or '..' parts") || m.includes("Use letters"))).toBe(true);
    expect(messages.some((m) => m.endsWith("Listed twice."))).toBe(true);
    expect(messages.some((m) => m.endsWith("The server writes this file."))).toBe(true);
    expect(messages.some((m) => m.endsWith("No version named 480p."))).toBe(true);
  });

  it("hands out upload URLs in batches of 200, in the manifest's order", async () => {
    const { id } = await newVideo();
    const segments = Array.from({ length: 249 }, (_, i) => `1080p/${String(i + 1).padStart(5, "0")}.m4s`);
    const files = ["1080p/index.m3u8", "1080p/init.mp4", ...segments].map((path) => ({ path, size: 10, sha256: "a".repeat(64) }));
    const manifest = {
      renditions: [
        {
          name: "1080p",
          width: 1920,
          height: 1080,
          frameRate: 30,
          bandwidth: 3_700_000,
          averageBandwidth: 2_500_000,
          codecs: "avc1.640028,mp4a.40.2",
          playlist: "1080p/index.m3u8",
          segments: 249,
        },
      ],
      files,
    };
    const opened = await call<Body>(env, "POST", `videos/${id}/versions`, { token, body: manifest });
    expect(opened.status).toBe(201);
    const body = VersionCreateResponse.parse(opened.body);
    expect(body).toMatchObject({ version: 1, status: "uploading", remaining: 51 });
    expect(body.uploads).toHaveLength(200);
    expect(body.uploads.slice(0, 3).map((u) => u.path)).toEqual(["1080p/index.m3u8", "1080p/init.mp4", "1080p/00001.m4s"]);
    const first = body.uploads[0]!;
    expect(first.method).toBe("PUT");
    expect(first.headers).toEqual({ "Content-Length": "10" });
    expect(new Date(first.expiresAt).getTime() - env.clock.now.getTime()).toBe(3600_000);

    const rest = files.slice(200).map((f) => f.path);
    const more = await call<Body>(env, "POST", `videos/${id}/versions/1/uploads`, { token, body: { paths: rest } });
    expect(more.status).toBe(200);
    expect(UploadsResponse.parse(more.body).uploads.map((u) => u.path)).toEqual(rest);

    const unknown = await call<Body>(env, "POST", `videos/${id}/versions/1/uploads`, { token, body: { paths: ["720p/00001.m4s"] } });
    expect(unknown.status).toBe(400);
    expect(unknown.body.error).toMatchObject({ code: "unknown_path", issues: [{ path: "720p/00001.m4s" }] });
    expect((await call(env, "POST", `videos/${id}/versions/9/uploads`, { token, body: { paths: rest } })).status).toBe(404);
  });

  it("checks each upload, turns 1080p on first, and is ready when every file is in", async () => {
    const { id } = await newVideo();
    const files = sampleFiles();
    const opened = await call<Body>(env, "POST", `videos/${id}/versions`, { token, body: await manifestFor(files) });
    const uploads = new Map((opened.body.uploads as { path: string; url: string; headers: Record<string, string> }[]).map((u) => [u.path, u]));
    const bytes = new Map(files.map((f) => [f.path, f.bytes]));

    // A local upload URL takes only the signed length.
    const wrong = await put(env, uploads.get("cover.jpg")!, new Uint8Array(5));
    expect(wrong.status).toBe(400);
    const tampered = new URL(uploads.get("cover.jpg")!.url);
    tampered.searchParams.set("key", `videos/${id}/1/other.jpg`);
    expect((await put(env, { url: tampered.toString(), headers: uploads.get("cover.jpg")!.headers }, bytes.get("cover.jpg")!)).status).toBe(403);

    const firstWave = files.filter((f) => !f.path.startsWith("2160p/") && !f.path.startsWith("720p/")).map((f) => f.path);
    for (const path of firstWave) expect((await put(env, uploads.get(path)!, bytes.get(path)!)).status).toBe(200);
    // An object of the wrong size, as a broken client might leave behind.
    await env.media.put(mediaKey(id, 1, "720p/init.mp4"), new Uint8Array(3));

    const partial = await call<Body>(env, "POST", `videos/${id}/versions/1/complete`, {
      token,
      body: { paths: [...firstWave, "720p/init.mp4", "2160p/init.mp4", "notes.txt"] },
    });
    expect(partial.status).toBe(200);
    const state = CompleteResponse.parse(partial.body);
    expect(state).toMatchObject({ version: 1, status: "uploading", active: true, uploaded: firstWave.length, total: files.length });
    expect(state.rejected).toEqual([
      { path: "2160p/init.mp4", reason: "missing" },
      { path: "720p/init.mp4", reason: "size_mismatch" },
      { path: "notes.txt", reason: "unknown_path" },
    ]);
    expect(state.renditions).toEqual([
      { name: "1080p", ready: true },
      { name: "2160p", ready: false },
      { name: "720p", ready: false },
    ]);

    const rest = files.filter((f) => !firstWave.includes(f.path)).map((f) => f.path);
    for (const path of rest) expect((await put(env, uploads.get(path)!, bytes.get(path)!)).status).toBe(200);
    const done = await call<Body>(env, "POST", `videos/${id}/versions/1/complete`, { token, body: { paths: rest } });
    expect(done.body).toMatchObject({ status: "ready", active: true, uploaded: files.length, rejected: [] });
    // Completing again is safe.
    const again = await call<Body>(env, "POST", `videos/${id}/versions/1/complete`, { token, body: { paths: rest } });
    expect(again.status).toBe(200);
    expect(again.body).toMatchObject({ status: "ready", active: true, rejected: [] });
  });

  it("keeps a video without 1080p-or-smaller off until such a version is ready", async () => {
    const { id } = await newVideo({ width: 3840, height: 2160 });
    const files = sampleFiles().filter((f) => !f.path.startsWith("1080p/") && !f.path.startsWith("720p/"));
    const opened = await call<Body>(env, "POST", `videos/${id}/versions`, { token, body: await manifestFor(files) });
    const bytes = new Map(files.map((f) => [f.path, f.bytes]));
    const nonVideo = files.filter((f) => !f.path.startsWith("2160p/")).map((f) => f.path);
    for (const u of opened.body.uploads as { path: string; url: string; headers: Record<string, string> }[]) {
      if (nonVideo.includes(u.path)) await put(env, u, bytes.get(u.path)!);
    }
    const first = await call<Body>(env, "POST", `videos/${id}/versions/1/complete`, { token, body: { paths: nonVideo } });
    expect(first.body).toMatchObject({ active: false, status: "uploading" });
  });

  it("makes v+1 active, retires v1 and deletes its files an hour later", async () => {
    const { id } = await publishVideo(env, token);
    const { version: second } = await publishVideo(env, token, { id, files: sampleFiles("v2") });
    expect(second).toBe(2);
    const rows = await env.deps.db.select().from(version).where(eq(version.videoId, id));
    expect(Object.fromEntries(rows.map((r) => [r.number, r.status]))).toEqual({ 1: "retired", 2: "ready" });

    const closed = await call<Body>(env, "POST", `videos/${id}/versions/1/complete`, { token, body: { paths: [] } });
    expect(closed.status).toBe(409);
    expect(closed.body.error.code).toBe("version_closed");
    expect((await call(env, "POST", `videos/${id}/versions/1/uploads`, { token, body: { paths: ["cover.jpg"] } })).status).toBe(409);

    // Still there for viewers mid-playback…
    await call(env, "GET", "comments", { token });
    await env.flush();
    expect(keysUnder(`videos/${id}/1/`).length).toBeGreaterThan(0);
    // …and gone after the grace period.
    const saved = env.clock.now;
    env.clock.now = new Date(saved.getTime() + RETIRED_GRACE_MS + 60_000);
    await call(env, "GET", "comments", { token });
    await env.flush();
    env.clock.now = saved;
    expect(keysUnder(`videos/${id}/1/`)).toEqual([]);
    expect(keysUnder(`videos/${id}/2/`).length).toBeGreaterThan(0);
    const [v1] = await env.deps.db.select().from(version).where(eq(version.videoId, id)).orderBy(version.number);
    expect(v1!.purgedAt).not.toBeNull();
  });

  it("drops 4K files and rows but never a version's last playable rendition", async () => {
    const { id } = await publishVideo(env, token);
    const [row] = await env.deps.db.select().from(video).where(eq(video.id, id));
    expect(await dropLargeRenditions(env.deps, row!)).toEqual(["2160p"]);
    expect(keysUnder(`videos/${id}/1/2160p/`)).toEqual([]);
    expect(keysUnder(`videos/${id}/1/1080p/`).length).toBeGreaterThan(0);

    const only4k = await publishVideo(env, token, {
      files: sampleFiles().filter((f) => !f.path.startsWith("1080p/") && !f.path.startsWith("720p/")),
      video: { width: 3840, height: 2160 },
    }).catch((error: Error) => error);
    // A 4K-only version never becomes active, so publishing it doesn't finish as "active"; drop must still keep it.
    expect(only4k).not.toBeInstanceOf(Error);
    const [row4k] = await env.deps.db.select().from(video).where(eq(video.id, (only4k as { id: string }).id));
    expect(await dropLargeRenditions(env.deps, row4k!)).toEqual([]);
  });
});

describe("invites", () => {
  it("creates personal links, stores only the token's hash, and revokes them", async () => {
    const { id, slug } = await newVideo({ access: "invited" });
    const reply = await call<Body>(env, "POST", `videos/${id}/invites`, { token, body: { name: "Dana", note: "Design review" } });
    expect(reply.status).toBe(201);
    const { invite: created } = InviteResponse.parse(reply.body);
    expect(created).toMatchObject({ name: "Dana", note: "Design review", revoked: false });
    const k = new URL(created.url).searchParams.get("k")!;
    expect(created.url).toBe(`${ORIGIN}/v/${slug}?k=${k}`);
    expect(k).toMatch(/^[A-Za-z0-9_-]{22}$/);
    const [row] = await env.deps.db.select().from(invite).where(eq(invite.id, created.id));
    expect(row!.tokenHash).toBe(await sha256Hex(k));

    expect((await call(env, "DELETE", `videos/${id}/invites/${created.id}`, { token })).status).toBe(204);
    expect((await call(env, "DELETE", `videos/${id}/invites/${created.id}`, { token })).status).toBe(404);
    expect((await call(env, "POST", `videos/${id}/invites`, { token, body: { name: "" } })).status).toBe(400);
  });
});

describe("comments", () => {
  it("lists a video's comments and every new comment since the last check", async () => {
    const { id } = await publishVideo(env, token);
    const [row] = await env.deps.db.select().from(video).where(eq(video.id, id));
    const base = { video: row!, version: 1, parentId: null, inviteId: null, isOwner: false, viewerId: "w1" };
    const first = await postComment(env.deps.db, { ...base, authorName: "Sam", body: "<b>Nice</b>", time: 3, now: env.clock.now });

    // Too new to be settled: it comes in the next poll, never between two.
    const early = await call<Body>(env, "GET", `videos/${id}/comments`, { token });
    expect(early.body.comments).toEqual([]);
    expect(new Date(early.body.serverTime).getTime()).toBe(env.clock.now.getTime() - COMMENT_SETTLE_MS);

    const saved = env.clock.now;
    env.clock.now = new Date(saved.getTime() + 60_000);
    const listed = await call<Body>(env, "GET", `videos/${id}/comments`, { token, headers: {} });
    const page = CommentsResponse.parse(listed.body);
    expect(page.comments.map((c) => c.id)).toEqual([first.id]);
    expect(page.comments[0]).toMatchObject({ body: "<b>Nice</b>", authorName: "Sam", version: 1, isOwner: false, invited: false });

    const later = await postComment(env.deps.db, { ...base, authorName: "Ana", body: "Second", time: 4, now: env.clock.now });
    env.clock.now = new Date(env.clock.now.getTime() + 60_000);
    const since = encodeURIComponent(page.serverTime);
    const fresh = await call<Body>(env, "GET", `comments?since=${since}`, { token });
    expect((fresh.body.comments as { id: string }[]).map((c) => c.id)).toEqual([later.id]);
    const perVideo = await call<Body>(env, "GET", `videos/${id}/comments?since=${since}`, { token });
    expect((perVideo.body.comments as { id: string }[]).map((c) => c.id)).toEqual([later.id]);
    env.clock.now = saved;

    expect((await call(env, "GET", "comments?since=yesterday", { token })).status).toBe(400);
  });
});

describe("routing", () => {
  it("answers 405 with Allow, and 404 for unknown routes", async () => {
    const wrong = await call(env, "GET", "videos", { token });
    expect(wrong.status).toBe(405);
    expect(wrong.headers.get("Allow")).toBe("POST");
    expect((await call(env, "GET", "nothing/here", { token })).status).toBe(404);
  });
});
