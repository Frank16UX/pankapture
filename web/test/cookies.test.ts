import { describe, expect, it } from "vitest";
import {
  cookiesAreSecure,
  issueMediaClaims,
  issueViewerClaims,
  MEDIA_COOKIE_SECONDS,
  mediaCookieName,
  parseCookies,
  readMediaClaims,
  readViewerClaims,
  serializeCookie,
} from "@/lib/cookies";
import { fromBase64Url, randomSlug, toBase64Url, timingSafeEqual } from "@/lib/crypto";

const SECRET = "media-secret-for-tests-0123456789abcdef";
const VIDEO = "6f1c3f0e-2a7b-4a59-9d0e-3c1b2a4d5e6f";
const now = new Date("2026-12-01T12:00:00Z");
const inFourHours = Math.floor(now.getTime() / 1000) + MEDIA_COOKIE_SECONDS;

describe("media cookie", () => {
  it("round-trips for the same video and version", async () => {
    const value = await issueMediaClaims(SECRET, { v: VIDEO, n: 3, e: inFourHours, w: "viewer1" });
    const claims = await readMediaClaims(SECRET, value, { videoId: VIDEO, version: 3, now });
    expect(claims).toMatchObject({ v: VIDEO, n: 3, w: "viewer1" });
  });

  it("refuses another version, another video, expiry, tampering and another key", async () => {
    const value = await issueMediaClaims(SECRET, { v: VIDEO, n: 3, e: inFourHours, w: "viewer1" });
    expect(await readMediaClaims(SECRET, value, { videoId: VIDEO, version: 2, now })).toBeNull();
    expect(await readMediaClaims(SECRET, value, { videoId: "00000000-0000-4000-8000-000000000000", version: 3, now })).toBeNull();
    const later = new Date((inFourHours + 1) * 1000);
    expect(await readMediaClaims(SECRET, value, { videoId: VIDEO, version: 3, now: later })).toBeNull();
    const [body, mac] = value.split(".");
    const forged = toBase64Url(new TextEncoder().encode(JSON.stringify({ v: VIDEO, n: 4, e: inFourHours, w: "x" })));
    expect(await readMediaClaims(SECRET, `${forged}.${mac}`, { videoId: VIDEO, version: 4, now })).toBeNull();
    expect(await readMediaClaims(`${SECRET}x`, `${body}.${mac}`, { videoId: VIDEO, version: 3, now })).toBeNull();
    expect(await readMediaClaims(SECRET, "garbage", { videoId: VIDEO, version: 3, now })).toBeNull();
    expect(await readMediaClaims(SECRET, undefined, { videoId: VIDEO, version: 3, now })).toBeNull();
  });

  it("is keyed separately from the viewer cookie", async () => {
    const viewer = await issueViewerClaims(SECRET, { v: VIDEO, w: "viewer1" });
    expect(await readMediaClaims(SECRET, viewer, { videoId: VIDEO, version: 1, now })).toBeNull();
  });

  it("is named per video", () => {
    expect(mediaCookieName(VIDEO)).toBe(`pkm_${VIDEO}`);
  });
});

describe("viewer cookie", () => {
  it("round-trips and is bound to its video", async () => {
    const value = await issueViewerClaims(SECRET, { v: VIDEO, w: "abc", i: "invite-1", n: "Dana" });
    expect(await readViewerClaims(SECRET, value, VIDEO)).toMatchObject({ w: "abc", i: "invite-1", n: "Dana" });
    expect(await readViewerClaims(SECRET, value, "00000000-0000-4000-8000-000000000000")).toBeNull();
  });
});

describe("cookie headers", () => {
  it("serializes the media cookie with the required attributes", () => {
    const header = serializeCookie(`pkm_${VIDEO}`, "a.b", { path: `/m/${VIDEO}/`, maxAge: MEDIA_COOKIE_SECONDS, secure: true });
    expect(header).toBe(`pkm_${VIDEO}=a.b; Path=/m/${VIDEO}/; Max-Age=14400; HttpOnly; Secure; SameSite=Lax`);
  });

  it("is Secure everywhere but plain-HTTP localhost", () => {
    expect(cookiesAreSecure(new URL("http://localhost:3000/"))).toBe(false);
    expect(cookiesAreSecure(new URL("http://127.0.0.1:3000/"))).toBe(false);
    expect(cookiesAreSecure(new URL("https://localhost/"))).toBe(true);
    expect(cookiesAreSecure(new URL("http://share.example.com/"))).toBe(true);
  });

  it("parses a Cookie header", () => {
    const cookies = parseCookies("a=1; pkm_x=y.z; empty=; b=%20two");
    expect(cookies.get("a")).toBe("1");
    expect(cookies.get("pkm_x")).toBe("y.z");
    expect(cookies.get("b")).toBe(" two");
  });
});

describe("crypto helpers", () => {
  it("makes 10-character alphanumeric slugs", () => {
    const slugs = new Set(Array.from({ length: 200 }, () => randomSlug()));
    expect(slugs.size).toBe(200);
    for (const slug of slugs) expect(slug).toMatch(/^[A-Za-z0-9]{10}$/);
  });

  it("round-trips base64url and compares in constant time", () => {
    const bytes = new Uint8Array([0, 255, 62, 63, 1, 2]);
    expect(fromBase64Url(toBase64Url(bytes))).toEqual(bytes);
    expect(fromBase64Url("not base64!")).toBeNull();
    expect(timingSafeEqual(new Uint8Array([1, 2]), new Uint8Array([1, 2]))).toBe(true);
    expect(timingSafeEqual(new Uint8Array([1, 2]), new Uint8Array([1, 3]))).toBe(false);
    expect(timingSafeEqual(new Uint8Array([1]), new Uint8Array([1, 2]))).toBe(false);
  });
});
