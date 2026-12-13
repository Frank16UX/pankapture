import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { chaptersToText, parseChaptersText } from "@/lib/chapters-text";
import { commentPage } from "@/lib/comments";
import type { Comment } from "@/lib/db/schema";
import { formatTime, spokenTime } from "@/lib/format";
import { r2Signer, localSigner, verifyLocalUpload } from "@/lib/media/uploads";
import { addressKey, clientAddress, hit, LIMITS, pruneRateLimits } from "@/lib/ratelimit";
import { readConfig } from "@/lib/env";
import { contentSecurityPolicy } from "@/middleware";
import { testEnv, type TestEnv } from "./helpers";

describe("rate limits", () => {
  let env: TestEnv;
  beforeAll(async () => {
    env = await testEnv();
  });
  afterAll(() => env.close());

  it("allows up to the limit per window, then refuses until the next window", async () => {
    const limit = { bucket: "test", max: 3, windowSeconds: 60 };
    const t0 = new Date("2026-12-01T12:00:10Z");
    const results = [];
    for (let i = 0; i < 4; i++) results.push(await hit(env.deps.db, limit, "k", t0));
    expect(results.map((r) => r.allowed)).toEqual([true, true, true, false]);
    expect(results[3]!.retryAfter).toBe(50);
    expect((await hit(env.deps.db, limit, "other", t0)).allowed).toBe(true);
    expect((await hit(env.deps.db, limit, "k", new Date("2026-12-01T12:01:00Z"))).allowed).toBe(true);
    await pruneRateLimits(env.deps.db, new Date("2026-12-03T00:00:00Z"));
    expect((await hit(env.deps.db, limit, "k", t0)).count).toBe(1);
  });

  it("matches the PRD: 10 comments an hour per viewer and per address", () => {
    expect(LIMITS.commentViewer).toMatchObject({ max: 10, windowSeconds: 3600 });
    expect(LIMITS.commentAddress).toMatchObject({ max: 10, windowSeconds: 3600 });
  });

  it("keys addresses with an HMAC, never the raw address", async () => {
    const headers = new Headers({ "cf-connecting-ip": "203.0.113.9", "x-forwarded-for": "198.51.100.1" });
    expect(clientAddress(headers)).toBe("203.0.113.9");
    expect(clientAddress(new Headers({ "x-forwarded-for": "198.51.100.1, 10.0.0.1" }))).toBe("198.51.100.1");
    const key = await addressKey("secret-0123456789abcdef0123456789ab", headers);
    expect(key).toMatch(/^[A-Za-z0-9_-]{22}$/);
    expect(key).not.toContain("203");
  });
});

describe("upload URLs", () => {
  const secret = "local-upload-secret-0123456789abcdef";
  const now = new Date("2026-12-01T12:00:00Z");
  const expires = new Date(now.getTime() + 3600_000);

  it("signs local upload URLs for one key and size, until they expire", async () => {
    const signed = await localSigner("http://localhost:3000", secret).sign("videos/a/1/720p/00001.m4s", 1234, expires);
    expect(signed.headers).toEqual({ "Content-Length": "1234" });
    const url = new URL(signed.url);
    expect(url.pathname).toBe("/api/local-upload");
    expect(await verifyLocalUpload(url, secret, now)).toEqual({ key: "videos/a/1/720p/00001.m4s", size: 1234 });
    expect(await verifyLocalUpload(url, secret, new Date(expires.getTime() + 1))).toBeNull();
    const bigger = new URL(url);
    bigger.searchParams.set("size", "99999");
    expect(await verifyLocalUpload(bigger, secret, now)).toBeNull();
    const elsewhere = new URL(url);
    elsewhere.searchParams.set("key", "videos/b/1/720p/00001.m4s");
    expect(await verifyLocalUpload(elsewhere, secret, now)).toBeNull();
    expect(await verifyLocalUpload(url, `${secret}x`, now)).toBeNull();
  });

  it("presigns R2 PUTs for one hour with the length signed in", async () => {
    // Fake credentials: signing is local and makes no request.
    const signer = r2Signer({ accountId: "0123456789abcdef", accessKeyId: "AKIDEXAMPLE", secretAccessKey: "not-a-real-secret", bucket: "media" });
    const signed = await signer.sign("videos/a/1/1080p/00001.m4s", 4096, new Date(Date.now() + 3600_000));
    const url = new URL(signed.url);
    expect(url.host).toBe("0123456789abcdef.r2.cloudflarestorage.com");
    expect(url.pathname).toBe("/media/videos/a/1/1080p/00001.m4s");
    expect(Number(url.searchParams.get("X-Amz-Expires"))).toBeLessThanOrEqual(3600);
    expect(Number(url.searchParams.get("X-Amz-Expires"))).toBeGreaterThan(3590);
    expect(url.searchParams.get("X-Amz-SignedHeaders")).toContain("content-length");
    expect(url.searchParams.get("X-Amz-Signature")).toMatch(/^[0-9a-f]{64}$/);
    expect(signed.headers).toEqual({ "Content-Length": "4096" });
  });
});

describe("configuration", () => {
  const secrets = { BETTER_AUTH_SECRET: "a".repeat(32), MEDIA_COOKIE_SECRET: "b".repeat(32) };

  it("refuses to run in production without secrets, R2 or a database", () => {
    expect(() => readConfig({}, undefined, true)).toThrow(/BETTER_AUTH_SECRET/);
    expect(() => readConfig({ ...secrets }, undefined, true)).toThrow(/R2_/);
    expect(() =>
      readConfig({ ...secrets, R2_ACCOUNT_ID: "a", R2_ACCESS_KEY_ID: "b", R2_SECRET_ACCESS_KEY: "c" }, undefined, true),
    ).toThrow(/DATABASE_URL/);
    expect(() => readConfig({ BETTER_AUTH_SECRET: "short", MEDIA_COOKIE_SECRET: "b".repeat(32) }, undefined, false)).toThrow(/32/);
  });

  it("needs all three R2 settings or none", () => {
    expect(() => readConfig({ ...secrets, R2_ACCOUNT_ID: "a" }, undefined, false)).toThrow(/all of/);
    expect(readConfig({ ...secrets }, undefined, false).r2).toBeNull();
  });

  it("normalizes SITE_URL to an origin", () => {
    expect(readConfig({ ...secrets, SITE_URL: "https://share.example.com/some/path" }, undefined, false).siteUrl).toBe(
      "https://share.example.com",
    );
  });
});

describe("content security policy", () => {
  it("allows only this site's scripts, with a nonce, and no framing", () => {
    const csp = contentSecurityPolicy("abc123", false);
    expect(csp).toContain("script-src 'self' 'nonce-abc123' 'strict-dynamic'");
    expect(csp).not.toContain("unsafe-eval");
    expect(csp).toContain("frame-ancestors 'none'");
    expect(csp).toContain("object-src 'none'");
    expect(csp).toContain("media-src 'self' blob:");
    expect(csp).not.toMatch(/https?:\/\//);
    expect(contentSecurityPolicy("n", true)).toContain("'unsafe-eval'");
  });
});

describe("comment polling pages", () => {
  const at = (ms: number, id = String(ms)) => ({ id, createdAt: new Date(ms) }) as Comment;
  const until = new Date(10_000);

  it("polls on from serverTime when the page isn't full", () => {
    const rows = [at(1), at(2)];
    expect(commentPage(rows, 3, until)).toEqual({ rows, cursor: until });
  });

  it("stops a full page before its last moment, so nothing past the limit is skipped", () => {
    // Two comments share the last moment: both come in the next poll.
    const page = commentPage([at(1), at(2), at(5, "a"), at(5, "b")], 4, until);
    expect(page.rows.map((c) => c.id)).toEqual(["1", "2"]);
    expect(page.cursor).toEqual(new Date(4));
  });

  it("moves on when a whole page is one moment", () => {
    const rows = [at(7, "a"), at(7, "b")];
    expect(commentPage(rows, 2, until)).toEqual({ rows, cursor: new Date(7) });
  });
});

describe("chapter text and time formats", () => {
  it("round-trips the owner's chapter lines", () => {
    const chapters = [
      { start: 0, title: "Intro", description: "" },
      { start: 65, title: "Setup", description: "Installing it" },
      { start: 3725, title: "Done", description: "" },
    ];
    const text = chaptersToText(chapters);
    expect(text).toBe("0:00 Intro\n1:05 Setup | Installing it\n1:02:05 Done");
    expect(parseChaptersText(`${text}\n\n`)).toEqual({ ok: true, chapters });
    expect(parseChaptersText("1:05.5 Half")).toEqual({ ok: true, chapters: [{ start: 65.5, title: "Half", description: "" }] });
    expect(parseChaptersText("0:00 Ok\nno time here")).toEqual({ ok: false, line: 2, text: "no time here" });
  });

  it("formats times for display and for screen readers", () => {
    expect(formatTime(75.4)).toBe("1:15");
    expect(formatTime(3725)).toBe("1:02:05");
    expect(spokenTime(75)).toBe("1 minute 15 seconds");
    expect(spokenTime(0)).toBe("0 seconds");
  });
});
