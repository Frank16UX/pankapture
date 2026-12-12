// Signed cookies: the media cookie that opens /m/<id>/ (WEB-9) and the
// viewer cookie that remembers a viewer's access for the browser session (WEB-5).
import { fromBase64Url, hmac, timingSafeEqual, toBase64Url, utf8, type KeyPurpose } from "./crypto";

const decoder = new TextDecoder();

async function sign(secret: string, purpose: KeyPurpose, payload: object): Promise<string> {
  const body = toBase64Url(utf8(JSON.stringify(payload)));
  const mac = toBase64Url(await hmac(secret, purpose, body));
  return `${body}.${mac}`;
}

async function verify(secret: string, purpose: KeyPurpose, value: string): Promise<unknown> {
  const dot = value.indexOf(".");
  if (dot <= 0) return null;
  const body = value.slice(0, dot);
  const mac = fromBase64Url(value.slice(dot + 1));
  if (!mac) return null;
  const expected = await hmac(secret, purpose, body);
  if (!timingSafeEqual(mac, expected)) return null;
  const bytes = fromBase64Url(body);
  if (!bytes) return null;
  try {
    return JSON.parse(decoder.decode(bytes)) as unknown;
  } catch {
    return null;
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

// ---------------------------------------------------------------------------
// Media cookie: pkm_<videoId>, Path=/m/<videoId>/, 4 hours.

export const MEDIA_COOKIE_SECONDS = 4 * 60 * 60;

export interface MediaClaims {
  /** Video ID. */
  v: string;
  /** Version number. */
  n: number;
  /** Expiry, Unix seconds. */
  e: number;
  /** Viewer ID ("owner" for the owner). */
  w: string;
}

export function mediaCookieName(videoId: string): string {
  return `pkm_${videoId}`;
}

export function issueMediaClaims(secret: string, claims: MediaClaims): Promise<string> {
  return sign(secret, "media-cookie", claims);
}

export async function readMediaClaims(
  secret: string,
  value: string | undefined,
  expected: { videoId: string; version: number; now: Date },
): Promise<MediaClaims | null> {
  if (!value) return null;
  const claims = await verify(secret, "media-cookie", value);
  if (!isRecord(claims)) return null;
  const { v, n, e, w } = claims;
  if (typeof v !== "string" || typeof n !== "number" || typeof e !== "number" || typeof w !== "string") return null;
  if (v !== expected.videoId || n !== expected.version) return null;
  if (e * 1000 <= expected.now.getTime()) return null;
  return { v, n, e, w };
}

// ---------------------------------------------------------------------------
// Viewer cookie: pkv_<videoId>, Path=/, browser session.

export interface ViewerClaims {
  /** Video ID. */
  v: string;
  /** Viewer ID: random, for rate limits and comment authorship. */
  w: string;
  /** Invite ID, when the viewer came through a personal link. */
  i?: string;
  /** Password fingerprint, when the viewer entered the video's password. */
  p?: string;
  /** Name to prefill for comments (an invitee's name). */
  n?: string;
}

export function viewerCookieName(videoId: string): string {
  return `pkv_${videoId}`;
}

export function issueViewerClaims(secret: string, claims: ViewerClaims): Promise<string> {
  return sign(secret, "viewer-cookie", claims);
}

export async function readViewerClaims(secret: string, value: string | undefined, videoId: string): Promise<ViewerClaims | null> {
  if (!value) return null;
  const claims = await verify(secret, "viewer-cookie", value);
  if (!isRecord(claims)) return null;
  const { v, w, i, p, n } = claims;
  if (v !== videoId || typeof w !== "string") return null;
  return {
    v,
    w,
    ...(typeof i === "string" ? { i } : {}),
    ...(typeof p === "string" ? { p } : {}),
    ...(typeof n === "string" ? { n } : {}),
  };
}

// ---------------------------------------------------------------------------
// Headers

export function parseCookies(header: string | null): Map<string, string> {
  const cookies = new Map<string, string>();
  if (!header) return cookies;
  for (const part of header.split(";")) {
    const eq = part.indexOf("=");
    if (eq <= 0) continue;
    const name = part.slice(0, eq).trim();
    const raw = part.slice(eq + 1).trim();
    if (!cookies.has(name)) {
      try {
        cookies.set(name, decodeURIComponent(raw));
      } catch {
        cookies.set(name, raw);
      }
    }
  }
  return cookies;
}

export interface CookieOptions {
  path: string;
  /** Seconds; omit for a browser-session cookie. */
  maxAge?: number;
  secure: boolean;
  httpOnly?: boolean;
  sameSite?: "Lax" | "Strict";
}

export function serializeCookie(name: string, value: string, options: CookieOptions): string {
  const parts = [`${name}=${encodeURIComponent(value)}`, `Path=${options.path}`];
  if (options.maxAge !== undefined) parts.push(`Max-Age=${Math.max(0, Math.floor(options.maxAge))}`);
  if (options.httpOnly !== false) parts.push("HttpOnly");
  if (options.secure) parts.push("Secure");
  parts.push(`SameSite=${options.sameSite ?? "Lax"}`);
  return parts.join("; ");
}

/** Cookies are `Secure` everywhere except plain-HTTP localhost during development. */
export function cookiesAreSecure(url: URL): boolean {
  const local = url.hostname === "localhost" || url.hostname === "127.0.0.1" || url.hostname === "[::1]";
  return url.protocol === "https:" || !local;
}
