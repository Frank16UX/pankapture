// Test setup: in-memory PGlite, an in-memory R2 stand-in, a controllable
// clock and the real handlers.
import { createAuth, createOwner } from "@/lib/auth";
import { handleApiRequest } from "@/lib/api/router";
import { sha256Hex } from "@/lib/crypto";
import { openMemoryDb } from "@/lib/db/local";
import type { Deps } from "@/lib/deps";
import { readConfig } from "@/lib/env";
import { handleLocalUpload } from "@/lib/media/local-upload";
import { MemoryBucket } from "@/lib/media/memory";
import { localSigner } from "@/lib/media/uploads";

export const ORIGIN = "http://localhost:3000";
export const OWNER = { email: "owner@example.test", password: "correct horse battery", name: "Pat Owner" };

export interface TestEnv {
  deps: Deps;
  media: MemoryBucket;
  clock: { now: Date };
  /** Runs the work handed to waitUntil. */
  flush: () => Promise<void>;
  close: () => Promise<void>;
}

export async function testEnv(): Promise<TestEnv> {
  const { db, close } = await openMemoryDb();
  const config = readConfig(
    {},
    { authSecret: "test-auth-secret-0123456789abcdefghij", mediaSecret: "test-media-secret-0123456789abcdefghi" },
    false,
  );
  const media = new MemoryBucket();
  const clock = { now: new Date("2026-12-01T12:00:00.000Z") };
  const background: Promise<unknown>[] = [];
  const deps: Deps = {
    db,
    media,
    config,
    auth: createAuth(db, config, ORIGIN),
    signer: localSigner(ORIGIN, config.mediaSecret),
    origin: ORIGIN,
    now: () => new Date(clock.now),
    waitUntil: (work) => background.push(work),
  };
  return {
    deps,
    media,
    clock,
    flush: async () => {
      while (background.length) await Promise.all(background.splice(0));
    },
    close,
  };
}

export interface Reply<T = unknown> {
  status: number;
  headers: Headers;
  body: T;
}

export async function call<T = Record<string, unknown>>(
  env: TestEnv,
  method: string,
  route: string,
  options: { token?: string; body?: unknown; headers?: Record<string, string> } = {},
): Promise<Reply<T>> {
  const headers: Record<string, string> = { ...options.headers };
  if (options.token) headers.Authorization = `Bearer ${options.token}`;
  if (options.body !== undefined) headers["Content-Type"] = "application/json";
  const response = await handleApiRequest(
    new Request(`${ORIGIN}/api/v1/${route}`, {
      method,
      headers,
      body: options.body === undefined ? undefined : JSON.stringify(options.body),
    }),
    env.deps,
  );
  const text = await response.text();
  return { status: response.status, headers: response.headers, body: (text ? JSON.parse(text) : null) as T };
}

/** Creates the owner and a device token for it. */
export async function signedInDevice(env: TestEnv): Promise<{ ownerId: string; token: string }> {
  const owner = await createOwner(env.deps.auth, env.deps.db, OWNER);
  const reply = await call<{ token: string }>(env, "POST", "devices", {
    body: { email: OWNER.email, password: OWNER.password, deviceName: "Test Mac" },
  });
  if (reply.status !== 201) throw new Error(`device sign-in failed: ${reply.status}`);
  return { ownerId: owner.id, token: reply.body.token };
}

export interface SampleFile {
  path: string;
  bytes: Uint8Array<ArrayBuffer>;
}

function bytes(text: string): Uint8Array<ArrayBuffer> {
  return new TextEncoder().encode(text);
}

function filler(label: string, length: number): Uint8Array<ArrayBuffer> {
  const out = new Uint8Array(length);
  for (let i = 0; i < length; i++) out[i] = (label.charCodeAt(i % label.length) + i) % 256;
  return out;
}

/** A small fake version: 2160p, 1080p and 720p plus the side files. */
export function sampleFiles(tag = "v1"): SampleFile[] {
  const media = (name: string, segments: number) => [
    { path: `${name}/index.m3u8`, bytes: bytes(`#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-MAP:URI="init.mp4"\n# ${tag}\n`) },
    { path: `${name}/init.mp4`, bytes: filler(`${name}-init-${tag}`, 64) },
    ...Array.from({ length: segments }, (_, i) => ({
      path: `${name}/${String(i + 1).padStart(5, "0")}.m4s`,
      bytes: filler(`${name}-${i}-${tag}`, 1000 + i),
    })),
  ];
  return [
    { path: "cover.jpg", bytes: filler(`cover-${tag}`, 300) },
    { path: "captions/en.vtt", bytes: bytes("WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nHello <b>there</b>\n") },
    { path: "chapters.vtt", bytes: bytes("WEBVTT\n\n00:00:00.000 --> 00:00:12.000\nStart\n") },
    { path: "transcript.json", bytes: bytes(JSON.stringify({ sentences: [{ start: 0, end: 2, text: "Hello there" }] })) },
    ...media("1080p", 2),
    ...media("2160p", 2),
    ...media("720p", 2),
    { path: "previews/thumbnails.vtt", bytes: bytes("WEBVTT\n\n00:00:00.000 --> 00:00:05.000\nsprite-1.jpg#xywh=0,0,160,90\n") },
    { path: "previews/sprite-1.jpg", bytes: filler(`sprite-${tag}`, 200) },
    { path: "download.mp4", bytes: filler(`download-${tag}`, 2048) },
  ];
}

export async function manifestFor(files: SampleFile[], chapters = [{ start: 0, title: "Start", description: "" }]) {
  const rendition = (name: string, width: number, height: number, bandwidth: number) => ({
    name,
    width,
    height,
    frameRate: 30,
    bandwidth,
    averageBandwidth: Math.round(bandwidth * 0.7),
    codecs: "avc1.640028,mp4a.40.2",
    playlist: `${name}/index.m3u8`,
    segments: files.filter((f) => f.path.startsWith(`${name}/`) && f.path.endsWith(".m4s")).length,
  });
  const names = new Set(files.map((f) => f.path.split("/")[0]));
  return {
    renditions: [
      rendition("2160p", 3840, 2160, 18_000_000),
      rendition("1080p", 1920, 1080, 3_700_000),
      rendition("720p", 1280, 720, 1_700_000),
    ].filter((r) => names.has(r.name)),
    captions: files.some((f) => f.path === "captions/en.vtt") ? [{ language: "en", label: "English", path: "captions/en.vtt" }] : [],
    chapters,
    files: await Promise.all(files.map(async (f) => ({ path: f.path, size: f.bytes.length, sha256: await sha256Hex(f.bytes) }))),
  };
}

/** PUTs through the local upload route, exactly as a client follows an upload URL. */
export async function put(env: TestEnv, upload: { url: string; headers: Record<string, string> }, body: Uint8Array<ArrayBuffer>) {
  return handleLocalUpload(new Request(upload.url, { method: "PUT", headers: upload.headers, body }), env.deps);
}

/** Creates a video, uploads every file and completes the version. */
export async function publishVideo(
  env: TestEnv,
  token: string,
  options: { files?: SampleFile[]; video?: Record<string, unknown>; id?: string } = {},
): Promise<{ id: string; slug: string; version: number }> {
  let id = options.id;
  let slug = "";
  if (!id) {
    const created = await call<{ video: { id: string; slug: string } }>(env, "POST", "videos", {
      token,
      body: { title: "Quarterly demo", duration: 12, width: 1920, height: 1080, ...options.video },
    });
    if (created.status !== 201) throw new Error(`create failed: ${JSON.stringify(created.body)}`);
    id = created.body.video.id;
    slug = created.body.video.slug;
  }
  const files = options.files ?? sampleFiles();
  const opened = await call<{ version: number; uploads: { path: string; url: string; headers: Record<string, string> }[] }>(
    env,
    "POST",
    `videos/${id}/versions`,
    { token, body: await manifestFor(files) },
  );
  if (opened.status !== 201) throw new Error(`version failed: ${JSON.stringify(opened.body)}`);
  const byPath = new Map(files.map((f) => [f.path, f.bytes]));
  for (const upload of opened.body.uploads) {
    const response = await put(env, upload, byPath.get(upload.path)!);
    if (response.status !== 200) throw new Error(`upload ${upload.path} failed: ${response.status}`);
  }
  const done = await call<{ active: boolean }>(env, "POST", `videos/${id}/versions/${opened.body.version}/complete`, {
    token,
    body: { paths: files.map((f) => f.path) },
  });
  if (done.status !== 200) throw new Error(`complete failed: ${JSON.stringify(done.body)}`);
  if (!slug) {
    const { video } = await import("@/lib/db/schema");
    const { eq } = await import("drizzle-orm");
    const [row] = await env.deps.db.select({ slug: video.slug }).from(video).where(eq(video.id, id));
    slug = row!.slug;
  }
  return { id, slug, version: opened.body.version };
}

/** A browser-style request to the site. */
export function browser(url: string, init: RequestInit & { cookie?: string } = {}): Request {
  const headers = new Headers(init.headers);
  if (init.cookie) headers.set("Cookie", init.cookie);
  if (init.method && init.method !== "GET" && init.method !== "HEAD" && !headers.has("Origin")) headers.set("Origin", ORIGIN);
  return new Request(url.startsWith("http") ? url : `${ORIGIN}${url}`, { ...init, headers });
}

/** Folds Set-Cookie headers into a Cookie header value, on top of an existing one. */
export function addCookies(header: string, ...responses: Response[]): string {
  const jar = new Map<string, string>();
  for (const pair of header.split(/;\s*/).filter(Boolean)) {
    const eq = pair.indexOf("=");
    jar.set(pair.slice(0, eq), pair.slice(eq + 1));
  }
  for (const response of responses) {
    for (const line of response.headers.getSetCookie()) {
      const [pair] = line.split(";");
      const eq = pair!.indexOf("=");
      jar.set(pair!.slice(0, eq), pair!.slice(eq + 1));
    }
  }
  return [...jar].map(([k, v]) => `${k}=${v}`).join("; ");
}
