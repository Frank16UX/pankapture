// Fixed-window counters in Postgres: Worker isolates share no memory, so the
// counts must live in the database. One upsert per hit, no transaction needed.
import { and, lt, sql } from "drizzle-orm";
import { hmac, toBase64Url } from "./crypto";
import type { Db } from "./db";
import { rateLimit } from "./db/schema";

export interface Limit {
  bucket: string;
  max: number;
  windowSeconds: number;
}

export const LIMITS = {
  /** Wrong (or right) password attempts per video and address. */
  password: { bucket: "password", max: 10, windowSeconds: 15 * 60 },
  /** Comments per viewer cookie, and separately per address (WEB-6). */
  commentViewer: { bucket: "comment-viewer", max: 10, windowSeconds: 60 * 60 },
  commentAddress: { bucket: "comment-address", max: 10, windowSeconds: 60 * 60 },
  /** Device sign-ins (they check the owner's password) per address. */
  deviceSignIn: { bucket: "device-sign-in", max: 10, windowSeconds: 15 * 60 },
} satisfies Record<string, Limit>;

export interface HitResult {
  allowed: boolean;
  count: number;
  /** Seconds until the window resets. */
  retryAfter: number;
}

export async function hit(db: Db, limit: Limit, key: string, now: Date): Promise<HitResult> {
  const windowMs = limit.windowSeconds * 1000;
  const start = Math.floor(now.getTime() / windowMs) * windowMs;
  const [row] = await db
    .insert(rateLimit)
    .values({ bucket: limit.bucket, key, windowStart: new Date(start), count: 1 })
    .onConflictDoUpdate({
      target: [rateLimit.bucket, rateLimit.key, rateLimit.windowStart],
      set: { count: sql`${rateLimit.count} + 1` },
    })
    .returning({ count: rateLimit.count });
  const count = row?.count ?? 1;
  return { allowed: count <= limit.max, count, retryAfter: Math.ceil((start + windowMs - now.getTime()) / 1000) };
}

/** Deletes counters from windows that ended more than a day ago. */
export async function pruneRateLimits(db: Db, now: Date): Promise<void> {
  await db.delete(rateLimit).where(and(lt(rateLimit.windowStart, new Date(now.getTime() - 24 * 60 * 60 * 1000))));
}

/** The client's address as Cloudflare reports it (or a local stand-in). */
export function clientAddress(headers: Headers): string {
  return (
    headers.get("cf-connecting-ip") ??
    headers.get("x-forwarded-for")?.split(",")[0]?.trim() ??
    headers.get("x-real-ip") ??
    "local"
  );
}

/** Addresses are never stored as such, only as a keyed hash. */
export async function addressKey(secret: string, headers: Headers): Promise<string> {
  return toBase64Url(await hmac(secret, "client-address", clientAddress(headers))).slice(0, 22);
}
