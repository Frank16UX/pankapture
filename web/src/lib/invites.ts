// Personal links for invited viewers (WEB-5): /v/<slug>?k=<token>.
//
// The token is 128 bits derived from the invite's ID with a server key, and
// only its SHA-256 is stored. A database leak reveals no working link, yet the
// owner's pages can show any invite's link again (they hold the key).
import { and, desc, eq, isNull } from "drizzle-orm";
import type { InviteJson } from "./api/contract";
import { iso } from "./api/http";
import { hmac, randomId, sha256Hex, toBase64Url } from "./crypto";
import type { Db } from "./db";
import { invite, type Invite, type Video } from "./db/schema";

export async function inviteToken(secret: string, inviteId: string): Promise<string> {
  return toBase64Url((await hmac(secret, "invite", inviteId)).slice(0, 16));
}

export function inviteUrl(origin: string, slug: string, token: string): string {
  return `${origin}/v/${slug}?k=${token}`;
}

export async function createInvite(
  db: Db,
  secret: string,
  row: Video,
  input: { name: string; note: string },
): Promise<{ invite: Invite; token: string }> {
  const id = randomId();
  const token = await inviteToken(secret, id);
  const [created] = await db
    .insert(invite)
    .values({ id, videoId: row.id, name: input.name, note: input.note, tokenHash: await sha256Hex(token) })
    .returning();
  return { invite: created!, token };
}

export async function inviteJson(secret: string, origin: string, row: Video, item: Invite): Promise<InviteJson> {
  return {
    id: item.id,
    name: item.name,
    note: item.note,
    url: inviteUrl(origin, row.slug, await inviteToken(secret, item.id)),
    createdAt: iso(item.createdAt),
    revoked: item.revokedAt !== null,
  };
}

/** The live invite a token opens, for this video. */
export async function findInviteByToken(db: Db, videoId: string, token: string): Promise<Invite | null> {
  if (!/^[A-Za-z0-9_-]{22}$/.test(token)) return null;
  const [row] = await db
    .select()
    .from(invite)
    .where(and(eq(invite.tokenHash, await sha256Hex(token)), eq(invite.videoId, videoId), isNull(invite.revokedAt)));
  return row ?? null;
}

export async function findLiveInvite(db: Db, videoId: string, inviteId: string): Promise<Invite | null> {
  const [row] = await db
    .select()
    .from(invite)
    .where(and(eq(invite.id, inviteId), eq(invite.videoId, videoId), isNull(invite.revokedAt)));
  return row ?? null;
}

export async function listInvites(db: Db, videoId: string): Promise<Invite[]> {
  return db.select().from(invite).where(eq(invite.videoId, videoId)).orderBy(desc(invite.createdAt));
}

export async function revokeInvite(db: Db, videoId: string, inviteId: string, now: Date): Promise<boolean> {
  const rows = await db
    .update(invite)
    .set({ revokedAt: now })
    .where(and(eq(invite.id, inviteId), eq(invite.videoId, videoId), isNull(invite.revokedAt)))
    .returning({ id: invite.id });
  return rows.length > 0;
}
