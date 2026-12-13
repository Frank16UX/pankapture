import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { handleMediaRequest } from "@/lib/media/gate";
import { handleSession } from "@/lib/watch";
import { addCookies, browser, call, publishVideo, sampleFiles, signedInDevice, testEnv, type TestEnv } from "./helpers";

let env: TestEnv;
let token: string;
let id: string;
let slug: string;
let cookie: string;

beforeAll(async () => {
  env = await testEnv();
  ({ token } = await signedInDevice(env));
  ({ id, slug } = await publishVideo(env, token));
  const session = await handleSession(browser(`/api/watch/${slug}/session`, { method: "POST" }), env.deps, slug);
  expect(session.status).toBe(200);
  cookie = addCookies("", session);
});
afterAll(() => env.close());

function media(path: string, init: RequestInit & { cookie?: string } = {}, version = "1", videoId = id) {
  return handleMediaRequest(browser(`/m/${videoId}/${version}/${path}`, { cookie, ...init }), env.deps, {
    id: videoId,
    version,
    path: path.split("/"),
  });
}

describe("media gate", () => {
  it("refuses requests without the media cookie, or with another version's", async () => {
    const none = await media("master.m3u8", { cookie: "" });
    expect(none.status).toBe(403);
    expect(await none.text()).toBe("Open the video's page to watch it.");
    expect((await media("master.m3u8", {}, "2")).status).toBe(403);
    expect((await media("1080p/00001.m4s", { cookie: cookie.replace(/pkm_[^=]+=([^;]+)/, (m, v) => m.replace(v, `${v}x`)) })).status).toBe(403);
  });

  it("stops honouring the cookie after four hours", async () => {
    const saved = env.clock.now;
    env.clock.now = new Date(saved.getTime() + 4 * 3600_000 + 1000);
    expect((await media("master.m3u8")).status).toBe(403);
    env.clock.now = saved;
  });

  it("writes the master playlist from the ready versions, 1080p first, with captions", async () => {
    const response = await media("master.m3u8");
    expect(response.status).toBe(200);
    expect(response.headers.get("Content-Type")).toBe("application/vnd.apple.mpegurl");
    expect(response.headers.get("Cache-Control")).toBe("private, no-cache");
    expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
    const body = await response.text();
    const uris = body.split("\n").filter((l) => l && !l.startsWith("#"));
    expect(uris).toEqual(["1080p/index.m3u8", "2160p/index.m3u8", "720p/index.m3u8"]);
    expect(body).toContain('URI="captions/en.m3u8"');
  });

  it("wraps each caption file in a one-segment playlist", async () => {
    const response = await media("captions/en.m3u8");
    expect(response.status).toBe(200);
    expect(await response.text()).toBe(
      "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:12\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:12.000,\nen.vtt\n#EXT-X-ENDLIST\n",
    );
    expect((await media("captions/fr.m3u8")).status).toBe(404);
    const vtt = await media("captions/en.vtt");
    expect(vtt.headers.get("Content-Type")).toBe("text/vtt; charset=utf-8");
    expect(await vtt.text()).toContain("Hello <b>there</b>");
  });

  it("serves chapters from the stored list", async () => {
    const response = await media("chapters.vtt");
    expect(await response.text()).toBe("WEBVTT\n\n1\n00:00:00.000 --> 00:00:12.000\nStart\n");
  });

  it("serves segments with byte ranges", async () => {
    const segment = sampleFiles().find((f) => f.path === "1080p/00001.m4s")!;
    const whole = await media("1080p/00001.m4s");
    expect(whole.status).toBe(200);
    expect(whole.headers.get("Content-Type")).toBe("video/mp4");
    expect(whole.headers.get("Cache-Control")).toBe("private, max-age=3600");
    expect(whole.headers.get("Accept-Ranges")).toBe("bytes");
    expect(new Uint8Array(await whole.arrayBuffer())).toEqual(segment.bytes);

    const part = await media("1080p/00001.m4s", { headers: { Range: "bytes=0-99" } });
    expect(part.status).toBe(206);
    expect(part.headers.get("Content-Range")).toBe(`bytes 0-99/${segment.bytes.length}`);
    expect(new Uint8Array(await part.arrayBuffer())).toEqual(segment.bytes.slice(0, 100));

    const tail = await media("1080p/00001.m4s", { headers: { Range: "bytes=-10" } });
    expect(new Uint8Array(await tail.arrayBuffer())).toEqual(segment.bytes.slice(-10));

    const beyond = await media("1080p/00001.m4s", { headers: { Range: "bytes=99999-" } });
    expect(beyond.status).toBe(416);
    expect(beyond.headers.get("Content-Range")).toBe(`bytes */${segment.bytes.length}`);

    const head = await media("1080p/00001.m4s", { method: "HEAD" });
    expect(head.status).toBe(200);
    expect(head.headers.get("Content-Length")).toBe(String(segment.bytes.length));
    expect(await head.text()).toBe("");
  });

  it("only offers the download when the owner allows it", async () => {
    expect((await media("download.mp4")).status).toBe(403);
    await call(env, "PATCH", `videos/${id}`, { token, body: { allowDownload: true, title: "Q4 demo: “final”" } });
    const response = await media("download.mp4");
    expect(response.status).toBe(200);
    expect(response.headers.get("Content-Disposition")).toBe(
      `attachment; filename="Q4 demo final.mp4"; filename*=UTF-8''${encodeURIComponent("Q4 demo final")}.mp4`,
    );
  });

  it("answers 404 for traversal, unknown types, bad IDs and missing files, and 405 for writes", async () => {
    expect((await media("../2/master.m3u8")).status).toBe(404);
    expect((await media("1080p/../../x.m4s")).status).toBe(404);
    expect((await media("cover.exe")).status).toBe(404);
    expect((await media("1080p/09999.m4s")).status).toBe(404);
    expect((await media("master.m3u8", {}, "0")).status).toBe(404);
    expect((await media("master.m3u8", {}, "1", "not-a-uuid")).status).toBe(404);
    expect((await media("master.m3u8", { method: "PUT", body: "x" })).status).toBe(405);
  });
});
