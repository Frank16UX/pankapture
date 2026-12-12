// pnpm smoke — end-to-end check against a real `next dev` (local bindings,
// PGlite in .data/smoke). It creates the owner, starts the dev server on a
// free port, gets a device token, seeds the sample through the API, then:
//   1. the watch page returns 200;
//   2. the media gate refuses without the cookie and serves the master
//      playlist and a byte range with it;
//   3. a comment posts;
//   4. an invited-only video refuses the clean link and accepts a personal link;
//   5. the password flow works.
// It stops the server it started (its own process group) when done.
import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import net from "node:net";
import path from "node:path";
import { fail } from "./lib";

const DATA_DIR = path.resolve(".data/smoke");
const EMAIL = "owner@example.test";
// A throwaway password for the throwaway local database the smoke test creates.
const PASSWORD = "smoke-test-password-1";
const env = { ...process.env, PK_DATA_DIR: DATA_DIR, NEXT_TELEMETRY_DISABLED: "1" };

let server: ChildProcess | null = null;
let serverLog = "";
let passed = 0;

function check(condition: unknown, label: string, detail = ""): void {
  if (!condition) throw new Error(`✗ ${label}${detail ? `: ${detail}` : ""}`);
  passed++;
  console.log(`✓ ${label}`);
}

function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const probe = net.createServer();
    probe.once("error", reject);
    probe.listen(0, "127.0.0.1", () => {
      const { port } = probe.address() as net.AddressInfo;
      probe.close(() => resolve(port));
    });
  });
}

/** A tiny cookie jar: name → value, ignoring paths (each request names its own). */
class Jar {
  private cookies = new Map<string, string>();
  take(response: Response): void {
    for (const line of response.headers.getSetCookie()) {
      const [pair] = line.split(";");
      const eq = pair!.indexOf("=");
      const name = pair!.slice(0, eq).trim();
      const value = pair!.slice(eq + 1).trim();
      if (/max-age=0/i.test(line) || value === "") this.cookies.delete(name);
      else this.cookies.set(name, value);
    }
  }
  has(prefix: string): boolean {
    return [...this.cookies.keys()].some((name) => name.startsWith(prefix));
  }
  header(): string {
    return [...this.cookies].map(([k, v]) => `${k}=${v}`).join("; ");
  }
}

async function main() {
  // 1. The owner account, created before the server opens the database.
  try {
    execFileSync("pnpm", ["exec", "tsx", "scripts/owner.ts", "create", "--email", EMAIL, "--name", "Smoke Owner"], {
      env: { ...env, PK_OWNER_PASSWORD: PASSWORD },
      stdio: ["ignore", "inherit", "pipe"],
    });
  } catch (error) {
    const stderr = String((error as { stderr?: Buffer }).stderr ?? "");
    if (!stderr.includes("exists already")) throw new Error(`owner:create failed: ${stderr}`);
    console.log("The smoke owner exists already.");
  }

  const port = await freePort();
  const origin = `http://localhost:${port}`;
  console.log(`Starting next dev on ${origin} …`);
  server = spawn("pnpm", ["exec", "next", "dev", "--port", String(port)], {
    env,
    detached: true,
    stdio: ["ignore", "pipe", "pipe"],
  });
  server.stdout?.on("data", (chunk: Buffer) => (serverLog += chunk.toString()));
  server.stderr?.on("data", (chunk: Buffer) => (serverLog += chunk.toString()));

  const deadline = Date.now() + 180_000;
  for (;;) {
    try {
      const response = await fetch(`${origin}/sign-in`);
      if (response.status === 200) break;
    } catch {
      // Not listening yet.
    }
    if (Date.now() > deadline) throw new Error(`next dev didn't come up:\n${serverLog.slice(-4000)}`);
    await new Promise((resolve) => setTimeout(resolve, 1000));
  }
  console.log("next dev is up.");

  const tokenResponse = await fetch(`${origin}/api/v1/devices`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ email: EMAIL, password: PASSWORD, deviceName: "Smoke test" }),
  });
  check(tokenResponse.status === 201, "device token issued", String(tokenResponse.status));
  const token = ((await tokenResponse.json()) as { token: string }).token;
  const api = async (method: string, route: string, body?: unknown) => {
    const response = await fetch(`${origin}/api/v1/${route}`, {
      method,
      headers: { Authorization: `Bearer ${token}`, ...(body ? { "Content-Type": "application/json" } : {}) },
      body: body ? JSON.stringify(body) : undefined,
    });
    if (!response.ok) throw new Error(`${method} ${route} → ${response.status}: ${await response.text()}`);
    return response.status === 204 ? null : ((await response.json()) as Record<string, unknown>);
  };

  console.log("Seeding the sample video …");
  const seeded = execFileSync("pnpm", ["exec", "tsx", "scripts/seed-sample.ts", "--url", origin, "--json", "--download"], {
    env: { ...env, PK_DEVICE_TOKEN: token },
    stdio: ["ignore", "pipe", "inherit"],
  }).toString();
  const video = JSON.parse(seeded.trim().split("\n").at(-1)!) as { id: string; slug: string; url: string; version: number };
  check(video.slug && video.version >= 1, "sample seeded through the API");

  // 2. The watch page.
  const viewer = new Jar();
  const page = await fetch(`${origin}/v/${video.slug}`);
  viewer.take(page);
  const html = await page.text();
  check(page.status === 200, "watch page returns 200", String(page.status));
  check(html.includes("Sample recording"), "watch page shows the title");
  check(/content-security-policy/i.test([...page.headers.keys()].join(" ")), "watch page sends a CSP");
  check(html.includes('property="og:image"'), "link video has Open Graph tags");

  // 3. The media gate.
  const media = `${origin}/m/${video.id}/${video.version}`;
  const refused = await fetch(`${media}/master.m3u8`);
  check(refused.status === 403, "media gate refuses without the cookie", String(refused.status));

  const session = await fetch(`${origin}/api/watch/${video.slug}/session`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Origin: origin, Cookie: viewer.header() },
    body: "{}",
  });
  viewer.take(session);
  check(session.status === 200 && viewer.has(`pkm_${video.id}`), "watch session sets the media cookie", String(session.status));
  const setCookie = session.headers.getSetCookie().find((c) => c.startsWith(`pkm_${video.id}=`)) ?? "";
  check(/HttpOnly/i.test(setCookie) && /SameSite=Lax/i.test(setCookie) && setCookie.includes(`Path=/m/${video.id}/`), "media cookie is HttpOnly, SameSite=Lax, scoped to /m/<id>/");

  const master = await fetch(`${media}/master.m3u8`, { headers: { Cookie: viewer.header() } });
  const masterText = await master.text();
  check(master.status === 200, "media gate serves the master playlist", String(master.status));
  check(master.headers.get("content-type")?.includes("mpegurl"), "master playlist content type");
  check(/private/.test(master.headers.get("cache-control") ?? ""), "media is Cache-Control: private");
  check(masterText.includes("#EXT-X-STREAM-INF") && masterText.includes("720p/index.m3u8"), "master lists the renditions");
  check(masterText.includes('TYPE=SUBTITLES') && masterText.includes("captions/en.m3u8"), "master has the subtitles group");
  const firstStream = masterText.split("\n").find((l) => l.endsWith(".m3u8") && !l.startsWith("#"));
  check(firstStream === "720p/index.m3u8", "the target rendition is listed first", firstStream);

  const range = await fetch(`${media}/720p/00001.m4s`, { headers: { Cookie: viewer.header(), Range: "bytes=0-99" } });
  const rangeBytes = new Uint8Array(await range.arrayBuffer());
  check(range.status === 206 && rangeBytes.length === 100, "media gate serves a byte range", `${range.status} ${rangeBytes.length}`);
  check(/^bytes 0-99\/\d+$/.test(range.headers.get("content-range") ?? ""), "Content-Range header", range.headers.get("content-range") ?? "");
  const subs = await fetch(`${media}/captions/en.m3u8`, { headers: { Cookie: viewer.header() } });
  check(subs.status === 200 && (await subs.text()).includes("en.vtt"), "subtitles playlist points at the VTT");
  const download = await fetch(`${media}/download.mp4`, { headers: { Cookie: viewer.header(), Range: "bytes=0-15" } });
  check(download.status === 206 && /attachment/.test(download.headers.get("content-disposition") ?? ""), "download is served as an attachment");

  // 4. A comment.
  const posted = await fetch(`${origin}/api/watch/${video.slug}/comments`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Origin: origin, Cookie: viewer.header() },
    body: JSON.stringify({ name: "Smoke Viewer", body: "<b>Looks good</b> at this moment.", time: 7.5, parentId: null }),
  });
  viewer.take(posted);
  check(posted.status === 201, "a comment posts", `${posted.status} ${posted.status === 201 ? "" : await posted.text()}`);
  const isOurs = (c: { body: string; time: number }) => c.body === "<b>Looks good</b> at this moment." && c.time === 7.5;
  // The app's API lists a comment once it is older than the settle window
  // (COMMENT_SETTLE_MS, 10 s), so a poll never misses one written meanwhile.
  const tooNew = (await api("GET", `videos/${video.id}/comments`)) as { comments: { body: string; time: number }[]; serverTime: string };
  check(!tooNew.comments.some(isOurs), "the API holds back a comment until it settles");
  await new Promise((resolve) => setTimeout(resolve, 11_000));
  const settled = (await api("GET", `videos/${video.id}/comments?since=${encodeURIComponent(tooNew.serverTime)}`)) as {
    comments: { body: string; time: number }[];
  };
  check(settled.comments.some(isOurs), "the next poll lists the comment, as plain text");

  // 5. Invited people only.
  await api("PATCH", `videos/${video.id}`, { access: "invited" });
  const stranger = new Jar();
  const clean = await fetch(`${origin}/v/${video.slug}`);
  stranger.take(clean);
  check(clean.status === 200 && (await clean.text()).includes("for invited people"), "invited-only video refuses the clean link");
  const strangerSession = await fetch(`${origin}/api/watch/${video.slug}/session`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Origin: origin, Cookie: stranger.header() },
    body: "{}",
  });
  check(strangerSession.status === 403, "no media cookie without an invite", String(strangerSession.status));
  const invite = (await api("POST", `videos/${video.id}/invites`, { name: "Dana", note: "smoke" })) as { invite: { url: string } };
  const personal = new URL(invite.invite.url);
  const guest = new Jar();
  const enter = await fetch(`${origin}${personal.pathname}${personal.search}`, { redirect: "manual" });
  guest.take(enter);
  check(enter.status === 303 && enter.headers.get("location") === `/v/${video.slug}`, "personal link redirects to the clean address", `${enter.status} ${enter.headers.get("location")}`);
  check(guest.has(`pkv_${video.id}`), "personal link sets the viewer cookie");
  const invited = await fetch(`${origin}/v/${video.slug}`, { headers: { Cookie: guest.header() } });
  const invitedHtml = await invited.text();
  check(invited.status === 200 && !invitedHtml.includes("for invited people") && invitedHtml.includes("Dana"), "personal link opens the video");
  const guestSession = await fetch(`${origin}/api/watch/${video.slug}/session`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Origin: origin, Cookie: guest.header() },
    body: "{}",
  });
  check(guestSession.status === 200, "invited viewer gets the media cookie", String(guestSession.status));
  const bogus = await fetch(`${origin}/v/${video.slug}?k=AAAAAAAAAAAAAAAAAAAAAA`, { redirect: "manual" });
  check(bogus.status === 303 && (bogus.headers.get("location") ?? "").includes("invite=invalid"), "a wrong personal link is refused");

  // 6. Password.
  await api("PATCH", `videos/${video.id}`, { access: "link", password: "open sesame" });
  const visitor = new Jar();
  const locked = await fetch(`${origin}/v/${video.slug}`);
  visitor.take(locked);
  const lockedHtml = await locked.text();
  check(lockedHtml.includes("Enter the password") && !lockedHtml.includes('property="og:image"'), "password video asks for the password, without link previews");
  const wrong = await fetch(`${origin}/v/${video.slug}/unlock`, {
    method: "POST",
    redirect: "manual",
    headers: { "Content-Type": "application/x-www-form-urlencoded", Origin: origin, Cookie: visitor.header() },
    body: new URLSearchParams({ password: "nope" }).toString(),
  });
  check(wrong.status === 303 && (wrong.headers.get("location") ?? "").includes("error=password"), "a wrong password is refused");
  const right = await fetch(`${origin}/v/${video.slug}/unlock`, {
    method: "POST",
    redirect: "manual",
    headers: { "Content-Type": "application/x-www-form-urlencoded", Origin: origin, Cookie: visitor.header() },
    body: new URLSearchParams({ password: "open sesame" }).toString(),
  });
  visitor.take(right);
  check(right.status === 303 && right.headers.get("location") === `/v/${video.slug}`, "the right password unlocks", `${right.status} ${right.headers.get("location")}`);
  const unlocked = await fetch(`${origin}/v/${video.slug}`, { headers: { Cookie: visitor.header() } });
  check(!(await unlocked.text()).includes("Enter the password"), "the page opens after the password");
  const visitorSession = await fetch(`${origin}/api/watch/${video.slug}/session`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Origin: origin, Cookie: visitor.header() },
    body: "{}",
  });
  check(visitorSession.status === 200, "the media cookie follows the password", String(visitorSession.status));

  console.log(`\nSmoke test passed: ${passed} checks.`);
}

function stopServer(): void {
  if (server?.pid && server.exitCode === null) {
    try {
      // The server and its workerd children share the group we started.
      process.kill(-server.pid, "SIGTERM");
    } catch {
      // Already gone.
    }
  }
}

main().then(
  () => {
    stopServer();
    process.exit(0);
  },
  (error: unknown) => {
    stopServer();
    if (serverLog) console.error(`--- next dev output (last 6000 characters) ---\n${serverLog.slice(-6000)}`);
    fail(error instanceof Error ? error.message : String(error));
  },
);
