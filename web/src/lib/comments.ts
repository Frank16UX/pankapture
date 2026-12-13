// Comments pinned to a moment, with one level of replies (WEB-6). Stored and
// returned as plain text; pages render them as text, never as HTML.
import { and, asc, eq, gt, inArray, isNull, lte, or } from "drizzle-orm";
import type { CommentJson } from "./api/contract";
import { iso } from "./api/http";
import { randomId } from "./crypto";
import type { Db } from "./db";
import { comment, video, type Comment, type Video } from "./db/schema";

export const MAX_COMMENT_LENGTH = 2000;
export const MAX_NAME_LENGTH = 80;

/**
 * The app polls with `since` = the last `serverTime`. `serverTime` lags this
 * far behind the clock and a page holds only comments up to it, so a comment
 * still being written when a poll runs lands in the next page, never between
 * two pages. Comments take their time from the same clock (deps.now()).
 */
export const COMMENT_SETTLE_MS = 10_000;

/** The window one poll covers: (since, until]. */
export interface CommentWindow {
  since?: Date;
  until?: Date;
}

function windowConditions(window: CommentWindow) {
  return [
    ...(window.since ? [gt(comment.createdAt, window.since)] : []),
    ...(window.until ? [lte(comment.createdAt, window.until)] : []),
  ];
}

export class CommentError extends Error {
  constructor(
    readonly code: "invalid_parent" | "invalid_body",
    message: string,
  ) {
    super(message);
  }
}

export function commentJson(row: Comment): CommentJson {
  return {
    id: row.id,
    videoId: row.videoId,
    version: row.version,
    parentId: row.parentId,
    authorName: row.authorName,
    isOwner: row.isOwner,
    invited: row.inviteId !== null,
    time: row.time,
    body: row.body,
    createdAt: iso(row.createdAt),
  };
}

/** Most comments one poll returns, per video and across the owner's videos. */
export const VIDEO_COMMENT_LIMIT = 2000;
export const OWNER_COMMENT_LIMIT = 500;

/**
 * One poll's comments and the `serverTime` to send as `since` next. A full
 * page may have more comments after it, so it ends just before its last
 * moment: the comments from there on come in the next poll instead of being
 * skipped. `rows` are oldest first, as the list functions return them.
 */
export function commentPage(rows: Comment[], limit: number, until: Date): { rows: Comment[]; cursor: Date } {
  if (rows.length < limit) return { rows, cursor: until };
  const last = rows[rows.length - 1]!.createdAt.getTime();
  const kept = rows.filter((row) => row.createdAt.getTime() < last);
  // A whole page written in one millisecond: go on past it rather than stall.
  if (kept.length === 0) return { rows, cursor: new Date(last) };
  return { rows: kept, cursor: new Date(last - 1) };
}

export async function listVideoComments(db: Db, videoId: string, window: CommentWindow = {}): Promise<Comment[]> {
  const conditions = [eq(comment.videoId, videoId), isNull(comment.deletedAt), ...windowConditions(window)];
  return db.select().from(comment).where(and(...conditions)).orderBy(asc(comment.createdAt)).limit(VIDEO_COMMENT_LIMIT);
}

/** New comments on every video of the owner (SH-7). */
export async function listOwnerComments(db: Db, ownerId: string, window: CommentWindow = {}): Promise<Comment[]> {
  const conditions = [eq(video.ownerId, ownerId), isNull(comment.deletedAt), ...windowConditions(window)];
  const rows = await db
    .select({ comment })
    .from(comment)
    .innerJoin(video, eq(comment.videoId, video.id))
    .where(and(...conditions))
    .orderBy(asc(comment.createdAt))
    .limit(OWNER_COMMENT_LIMIT);
  return rows.map((r) => r.comment);
}

/** Collapses whitespace runs inside lines and trims; keeps line breaks (at most two in a row). */
export function cleanBody(text: string): string {
  return text
    .replace(/\r\n?/g, "\n")
    // Control characters other than newline and tab.
    .replace(/[\u0000-\u0008\u000B-\u001F\u007F]/g, "")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

export interface NewComment {
  video: Video;
  version: number;
  parentId: string | null;
  authorName: string;
  body: string;
  time: number;
  inviteId: string | null;
  isOwner: boolean;
  viewerId: string | null;
  /** deps.now(): the clock `serverTime` uses too. */
  now: Date;
}

export async function postComment(db: Db, input: NewComment): Promise<Comment> {
  const body = cleanBody(input.body);
  if (body.length === 0 || body.length > MAX_COMMENT_LENGTH) {
    throw new CommentError("invalid_body", `Write between 1 and ${MAX_COMMENT_LENGTH} characters.`);
  }
  let parentId: string | null = null;
  let time = Math.min(Math.max(0, input.time), input.video.duration);
  if (input.parentId) {
    const [parent] = await db
      .select()
      .from(comment)
      .where(and(eq(comment.id, input.parentId), eq(comment.videoId, input.video.id), isNull(comment.deletedAt)));
    // Replies go one level deep: a reply to a reply joins its thread.
    if (!parent) throw new CommentError("invalid_parent", "That comment isn't there anymore.");
    parentId = parent.parentId ?? parent.id;
    time = parent.time;
  }
  const [created] = await db
    .insert(comment)
    .values({
      id: randomId(),
      videoId: input.video.id,
      version: input.version,
      parentId,
      authorName: input.authorName.trim().slice(0, MAX_NAME_LENGTH),
      inviteId: input.inviteId,
      isOwner: input.isOwner,
      time: Math.round(time * 1000) / 1000,
      body,
      viewerId: input.viewerId,
      createdAt: input.now,
    })
    .returning();
  return created!;
}

/** Hides a comment and its replies. */
export async function deleteComment(db: Db, videoId: string, commentId: string, now: Date): Promise<boolean> {
  const rows = await db
    .update(comment)
    .set({ deletedAt: now })
    .where(and(eq(comment.videoId, videoId), or(eq(comment.id, commentId), eq(comment.parentId, commentId)), isNull(comment.deletedAt)))
    .returning({ id: comment.id });
  return rows.length > 0;
}

export async function commentCounts(db: Db, videoIds: string[]): Promise<Map<string, number>> {
  if (videoIds.length === 0) return new Map();
  const rows = await db
    .select({ videoId: comment.videoId })
    .from(comment)
    .where(and(inArray(comment.videoId, videoIds), isNull(comment.deletedAt)));
  const counts = new Map<string, number>();
  for (const r of rows) counts.set(r.videoId, (counts.get(r.videoId) ?? 0) + 1);
  return counts;
}
