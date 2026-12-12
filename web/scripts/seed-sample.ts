// pnpm seed:sample [--url http://localhost:3000] [--title …] [--access link|invited]
//                  [--download] [--json]
//
// Makes a short test video with ffmpeg the way the Mac app lays it out
// (SHARING.md §4): an fMP4 HLS ladder (720p and 480p, 6 s segments, aligned
// keyframes), captions/en.vtt, chapters.vtt, transcript.json, a previews
// sprite with its VTT, cover.jpg and download.mp4. Then it uploads them
// through the real API and the upload URLs it returns, as the app will.
//
// Auth: PK_DEVICE_TOKEN, or the owner's email and password to get one
// (PK_OWNER_EMAIL and PK_OWNER_PASSWORD, or asked for in a terminal).
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { parseArgs } from "node:util";
import { ask, askHidden, fail, loadLocalEnv } from "./lib";

loadLocalEnv();

const FFMPEG = process.env.FFMPEG ?? "/opt/homebrew/bin/ffmpeg";
const DURATION = 30;
const SEGMENT = 6;
const FPS = 30;

const { values } = parseArgs({
  options: {
    url: { type: "string", default: process.env.PK_SITE_URL ?? "http://localhost:3000" },
    title: { type: "string", default: "Sample recording" },
    access: { type: "string", default: "link" },
    download: { type: "boolean", default: false },
    json: { type: "boolean", default: false },
  },
});
const base = new URL(values.url!).origin;
const log = (message: string) => {
  if (!values.json) console.log(message);
};

// ---------------------------------------------------------------------------
// Media

interface Rendition {
  name: string;
  width: number;
  height: number;
  bitrate: number;
  level: string;
  codecs: string;
}

const LADDER: Rendition[] = [
  { name: "720p", width: 1280, height: 720, bitrate: 1_250_000, level: "3.1", codecs: "avc1.64001f,mp4a.40.2" },
  { name: "480p", width: 854, height: 480, bitrate: 550_000, level: "3.0", codecs: "avc1.64001e,mp4a.40.2" },
];

const CUES = [
  [0, 6, "This is a sample recording made for testing the share site."],
  [6, 12, "The picture is a test pattern with a running clock."],
  [12, 18, "Each version is cut into six second segments."],
  [18, 24, "Captions, chapters and a transcript come along with it."],
  [24, 30, "That's the end of the sample."],
] as const;

const CHAPTERS = [
  { start: 0, title: "Introduction", description: "What this sample is for." },
  { start: 12, title: "Segments", description: "How the versions are cut." },
  { start: 24, title: "Wrap-up", description: "" },
];

function vttTime(seconds: number): string {
  const ms = Math.round(seconds * 1000);
  const h = String(Math.floor(ms / 3_600_000)).padStart(2, "0");
  const m = String(Math.floor((ms % 3_600_000) / 60_000)).padStart(2, "0");
  const s = String(Math.floor((ms % 60_000) / 1000)).padStart(2, "0");
  return `${h}:${m}:${s}.${String(ms % 1000).padStart(3, "0")}`;
}

function ffmpeg(args: string[]): void {
  execFileSync(FFMPEG, ["-hide_banner", "-loglevel", "error", "-y", ...args], { stdio: ["ignore", "ignore", "inherit"] });
}

const SOURCE = [
  "-f", "lavfi", "-i", `testsrc2=size=1920x1080:rate=${FPS}:duration=${DURATION}`,
  "-f", "lavfi", "-i", `sine=frequency=440:sample_rate=48000:duration=${DURATION}`,
];

function encodeRendition(dir: string, r: Rendition): void {
  const out = path.join(dir, r.name);
  fs.mkdirSync(out, { recursive: true });
  const gop = FPS * SEGMENT;
  ffmpeg([
    ...SOURCE,
    "-map", "0:v", "-map", "1:a",
    "-vf", `scale=${r.width}:${r.height}`,
    "-c:v", "libx264", "-profile:v", "high", "-level:v", r.level, "-pix_fmt", "yuv420p", "-preset", "veryfast",
    "-b:v", String(r.bitrate), "-maxrate", String(r.bitrate * 2), "-bufsize", String(r.bitrate * 2),
    "-g", String(gop), "-keyint_min", String(gop), "-sc_threshold", "0",
    "-force_key_frames", `expr:gte(t,n_forced*${SEGMENT})`,
    "-c:a", "aac", "-b:a", "96k", "-ac", "2",
    "-f", "hls", "-hls_time", String(SEGMENT), "-hls_playlist_type", "vod",
    "-hls_segment_type", "fmp4", "-hls_fmp4_init_filename", "init.mp4",
    "-start_number", "1", "-hls_segment_filename", path.join(out, "%05d.m4s"),
    path.join(out, "index.m3u8"),
  ]);
}

function buildMedia(dir: string): void {
  fs.mkdirSync(dir, { recursive: true });
  for (const r of LADDER) encodeRendition(dir, r);

  fs.mkdirSync(path.join(dir, "captions"), { recursive: true });
  fs.writeFileSync(
    path.join(dir, "captions/en.vtt"),
    `WEBVTT\n\n${CUES.map(([a, b, text]) => `${vttTime(a)} --> ${vttTime(b)}\n${text}`).join("\n\n")}\n`,
  );
  fs.writeFileSync(
    path.join(dir, "chapters.vtt"),
    `WEBVTT\n\n${CHAPTERS.map((c, i) => `${vttTime(c.start)} --> ${vttTime(CHAPTERS[i + 1]?.start ?? DURATION)}\n${c.title}`).join("\n\n")}\n`,
  );
  fs.writeFileSync(
    path.join(dir, "transcript.json"),
    JSON.stringify({ language: "en", sentences: CUES.map(([start, end, text]) => ({ start, end, text })) }, null, 2),
  );

  // Scrub previews: one 160 × 90 frame every 5 s, tiled 4 × 2 into one sprite.
  fs.mkdirSync(path.join(dir, "previews"), { recursive: true });
  ffmpeg([
    "-f", "lavfi", "-i", `testsrc2=size=1280x720:rate=${FPS}:duration=${DURATION}`,
    "-vf", "fps=1/5,scale=160:90,tile=4x2", "-frames:v", "1", "-q:v", "4",
    path.join(dir, "previews/sprite-1.jpg"),
  ]);
  const frames = Math.ceil(DURATION / 5);
  const cues = Array.from({ length: frames }, (_, i) => {
    const x = (i % 4) * 160;
    const y = Math.floor(i / 4) * 90;
    return `${vttTime(i * 5)} --> ${vttTime(Math.min(DURATION, (i + 1) * 5))}\nsprite-1.jpg#xywh=${x},${y},160,90`;
  });
  fs.writeFileSync(path.join(dir, "previews/thumbnails.vtt"), `WEBVTT\n\n${cues.join("\n\n")}\n`);

  ffmpeg([
    "-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=1:duration=1",
    "-frames:v", "1", "-q:v", "3", path.join(dir, "cover.jpg"),
  ]);

  ffmpeg([
    ...SOURCE,
    "-map", "0:v", "-map", "1:a",
    "-vf", "scale=1280:720", "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-b:v", "2000000",
    "-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart",
    path.join(dir, "download.mp4"),
  ]);
}

/** Peak and average bits per second of a media playlist's segments. */
function measure(dir: string, r: Rendition): { bandwidth: number; averageBandwidth: number; segments: number } {
  const playlist = fs.readFileSync(path.join(dir, r.name, "index.m3u8"), "utf8").split("\n");
  let peak = 0;
  let bits = 0;
  let seconds = 0;
  let segments = 0;
  for (let i = 0; i < playlist.length; i++) {
    const match = /^#EXTINF:([\d.]+)/.exec(playlist[i]!);
    if (!match) continue;
    const duration = Number(match[1]);
    const size = fs.statSync(path.join(dir, r.name, playlist[i + 1]!.trim())).size * 8;
    peak = Math.max(peak, size / duration);
    bits += size;
    seconds += duration;
    segments++;
  }
  return { bandwidth: Math.ceil(peak), averageBandwidth: Math.ceil(bits / seconds), segments };
}

/** Upload order from SHARING.md §5: small files first, then the target version, then the rest. */
function uploadRank(file: string): number {
  if (file === "cover.jpg") return 0;
  if (file.startsWith("captions/") || file === "chapters.vtt" || file === "transcript.json") return 1;
  if (file.startsWith("720p/")) return 2;
  if (file.startsWith("480p/")) return 3;
  if (file.startsWith("previews/")) return 4;
  return 5;
}

function listFiles(dir: string, includeDownload: boolean): { path: string; size: number; sha256: string }[] {
  const out: { path: string; size: number; sha256: string }[] = [];
  const walk = (rel: string) => {
    for (const entry of fs.readdirSync(path.join(dir, rel), { withFileTypes: true })) {
      const child = rel ? `${rel}/${entry.name}` : entry.name;
      if (entry.isDirectory()) walk(child);
      else if (!entry.name.startsWith(".") && (includeDownload || child !== "download.mp4")) {
        const bytes = fs.readFileSync(path.join(dir, child));
        out.push({ path: child, size: bytes.length, sha256: createHash("sha256").update(bytes).digest("hex") });
      }
    }
  };
  walk("");
  return out.sort((a, b) => uploadRank(a.path) - uploadRank(b.path) || a.path.localeCompare(b.path));
}

// ---------------------------------------------------------------------------
// API

interface Upload {
  path: string;
  url: string;
  method: "PUT";
  headers: Record<string, string>;
}

let token = process.env.PK_DEVICE_TOKEN ?? "";

async function api<T>(method: string, route: string, body?: unknown): Promise<T> {
  const response = await fetch(`${base}/api/v1/${route}`, {
    method,
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(body !== undefined ? { "Content-Type": "application/json" } : {}),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await response.text();
  if (!response.ok) throw new Error(`${method} /api/v1/${route} → ${response.status}: ${text}`);
  return (text ? JSON.parse(text) : {}) as T;
}

async function put(dir: string, upload: Upload): Promise<void> {
  const bytes = fs.readFileSync(path.join(dir, upload.path));
  for (let attempt = 1; ; attempt++) {
    const response = await fetch(upload.url, { method: upload.method, headers: upload.headers, body: bytes });
    if (response.ok) return;
    if (attempt >= 3) throw new Error(`PUT ${upload.path} → ${response.status}: ${await response.text()}`);
    await new Promise((resolve) => setTimeout(resolve, 500 * 2 ** attempt));
  }
}

async function pool<T>(items: T[], size: number, work: (item: T) => Promise<void>): Promise<void> {
  let next = 0;
  await Promise.all(
    Array.from({ length: Math.min(size, items.length) }, async () => {
      while (next < items.length) await work(items[next++]!);
    }),
  );
}

async function main() {
  if (!token) {
    const interactive = process.stdin.isTTY && !values.json;
    const email = process.env.PK_OWNER_EMAIL || (interactive ? await ask("Owner email: ") : "");
    const password = process.env.PK_OWNER_PASSWORD || (interactive ? await askHidden("Owner password: ") : "");
    if (!email || !password) fail("Set PK_DEVICE_TOKEN, or PK_OWNER_EMAIL and PK_OWNER_PASSWORD.");
    const device = await api<{ token: string }>("POST", "devices", { email, password, deviceName: "Sample seeder" });
    token = device.token;
    log("Got a device token.");
  }

  const dir = path.resolve(process.env.PK_DATA_DIR ?? ".data", "seed", "sample-v1");
  if (!fs.existsSync(path.join(dir, "download.mp4"))) {
    log(`Encoding the sample into ${dir} …`);
    buildMedia(dir);
  }

  const created = await api<{ video: { id: string; slug: string; url: string } }>("POST", "videos", {
    title: values.title,
    summary: "A 30-second test pattern with captions, chapters and a transcript.",
    duration: DURATION,
    width: 1280,
    height: 720,
    access: values.access === "invited" ? "invited" : "link",
    allowDownload: values.download,
    allowComments: true,
  });
  const { id, slug, url } = created.video;
  log(`Created ${url}`);

  const files = listFiles(dir, values.download!);
  const manifest = {
    renditions: LADDER.map((r) => ({
      name: r.name,
      width: r.width,
      height: r.height,
      frameRate: FPS,
      codecs: r.codecs,
      playlist: `${r.name}/index.m3u8`,
      ...measure(dir, r),
    })),
    captions: [{ language: "en", label: "English", path: "captions/en.vtt" }],
    chapters: CHAPTERS,
    files,
  };
  const opened = await api<{ version: number; uploads: Upload[]; remaining: number }>("POST", `videos/${id}/versions`, manifest);
  const v = opened.version;
  let uploads = opened.uploads;
  const pending = new Set(files.map((f) => f.path));
  while (uploads.length) {
    await pool(uploads, 4, (u) => put(dir, u));
    for (const u of uploads) pending.delete(u.path);
    const more = [...pending].slice(0, 200);
    uploads = more.length ? (await api<{ uploads: Upload[] }>("POST", `videos/${id}/versions/${v}/uploads`, { paths: more })).uploads : [];
  }
  log(`Uploaded ${files.length} files.`);

  const done = await api<{ status: string; active: boolean; rejected: unknown[] }>("POST", `videos/${id}/versions/${v}/complete`, {
    paths: files.map((f) => f.path),
  });
  if (done.rejected.length) fail(`The server rejected: ${JSON.stringify(done.rejected)}`);
  if (!done.active) fail(`Version ${v} isn't active (status ${done.status}).`);
  log(`Version ${v} is ${done.status} and live at ${url}`);
  if (values.json) console.log(JSON.stringify({ id, slug, url, version: v }));
}

main().catch((error: unknown) => fail(error instanceof Error ? error.message : String(error)));
