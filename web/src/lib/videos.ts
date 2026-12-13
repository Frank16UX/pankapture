import { and, asc, desc, eq, ilike, ne, or } from "drizzle-orm";
import { iso, isoOrNull } from "./api/http";
import type { VideoCreateInput, VideoJson, VideoPatchInput } from "./api/contract";
import { randomId, randomSlug } from "./crypto";
import type { Db } from "./db";
import { version, video, type Chapter, type Version, type Video } from "./db/schema";
import type { Deps } from "./deps";
import { deletePrefix, videoPrefix } from "./media/store";
import { hashVideoPassword } from "./password";

export function videoUrl(origin: string, slug: string): string {
  return `${origin}/v/${slug}`;
}

export function isUniqueViolation(error: unknown): boolean {
  for (let e: unknown = error; e; e = (e as { cause?: unknown }).cause) {
    if ((e as { code?: unknown }).code === "23505") return true;
  }
  return false;
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function isVideoId(id: string): boolean {
  return UUID.test(id);
}

export async function findOwnedVideo(db: Db, ownerId: string, id: string): Promise<Video | null> {
  if (!isVideoId(id)) return null;
  const [row] = await db.select().from(video).where(and(eq(video.id, id), eq(video.ownerId, ownerId)));
  return row ?? null;
}

export async function findVideoBySlug(db: Db, slug: string): Promise<Video | null> {
  if (!/^[A-Za-z0-9]{10}$/.test(slug)) return null;
  const [row] = await db.select().from(video).where(eq(video.slug, slug));
  return row ?? null;
}

export async function versionsOf(db: Db, videoId: string): Promise<Version[]> {
  return db.select().from(version).where(eq(version.videoId, videoId)).orderBy(asc(version.number));
}

/** The chapters viewers see: the active version's, or else the newest one's. */
export function currentChapters(row: Video, versions: Version[]): Chapter[] {
  const active = versions.find((v) => v.number === row.activeVersion);
  const latest = versions.at(-1);
  return (active ?? latest)?.chapters ?? [];
}

export function videoJson(row: Video, versions: Version[], origin: string): VideoJson {
  return {
    id: row.id,
    slug: row.slug,
    url: videoUrl(origin, row.slug),
    title: row.title,
    summary: row.summary,
    duration: row.duration,
    width: row.width,
    height: row.height,
    access: row.access,
    hasPassword: row.passwordHash !== null,
    expiresAt: isoOrNull(row.expiresAt),
    allowDownload: row.allowDownload,
    allowComments: row.allowComments,
    status: row.activeVersion === null ? "processing" : "ready",
    activeVersion: row.activeVersion,
    latestVersion: versions.at(-1)?.number ?? null,
    chapters: currentChapters(row, versions).map((c) => ({ start: c.start, title: c.title, description: c.description })),
    createdAt: iso(row.createdAt),
    updatedAt: iso(row.updatedAt),
  };
}

export function normalizeChapters(chapters: { start: number; title: string; description?: string }[]): Chapter[] {
  return chapters
    .map((c) => ({ start: Math.round(c.start * 1000) / 1000, title: c.title.trim(), description: (c.description ?? "").trim() }))
    .sort((a, b) => a.start - b.start);
}

export async function createVideo(deps: Deps, ownerId: string, input: VideoCreateInput): Promise<Video> {
  const passwordHash = input.password ? await hashVideoPassword(input.password) : null;
  for (let attempt = 0; ; attempt++) {
    try {
      const [row] = await deps.db
        .insert(video)
        .values({
          id: randomId(),
          slug: randomSlug(10),
          ownerId,
          title: input.title,
          summary: input.summary,
          duration: input.duration,
          width: input.width,
          height: input.height,
          access: input.access,
          passwordHash,
          expiresAt: input.expiresAt ? new Date(input.expiresAt) : null,
          allowDownload: input.allowDownload,
          allowComments: input.allowComments,
        })
        .returning();
      return row!;
    } catch (error) {
      // A slug collision is astronomically rare; try another.
      if (attempt < 3 && isUniqueViolation(error)) continue;
      throw error;
    }
  }
}

export async function updateVideo(deps: Deps, row: Video, patch: VideoPatchInput): Promise<Video> {
  const set: Partial<typeof video.$inferInsert> = { updatedAt: deps.now() };
  if (patch.title !== undefined) set.title = patch.title;
  if (patch.summary !== undefined) set.summary = patch.summary;
  if (patch.access !== undefined) set.access = patch.access;
  if (patch.allowDownload !== undefined) set.allowDownload = patch.allowDownload;
  if (patch.allowComments !== undefined) set.allowComments = patch.allowComments;
  if (patch.expiresAt !== undefined) set.expiresAt = patch.expiresAt ? new Date(patch.expiresAt) : null;
  if (patch.password !== undefined) set.passwordHash = patch.password === null ? null : await hashVideoPassword(patch.password);
  const [updated] = await deps.db.update(video).set(set).where(eq(video.id, row.id)).returning();
  if (patch.chapters !== undefined) {
    // Edits apply to what viewers see and to any version still uploading.
    await deps.db
      .update(version)
      .set({ chapters: normalizeChapters(patch.chapters) })
      .where(and(eq(version.videoId, row.id), ne(version.status, "retired")));
  }
  return updated!;
}

/** Deletes the files first, then the rows, so a failure can simply be retried. */
export async function deleteVideo(deps: Deps, row: Video): Promise<void> {
  await deletePrefix(deps.media, videoPrefix(row.id));
  await deps.db.delete(video).where(eq(video.id, row.id));
}

export async function listOwnerVideos(db: Db, ownerId: string, query = ""): Promise<Video[]> {
  const q = query.trim().slice(0, 100);
  const pattern = `%${q.replace(/[\\%_]/g, (c) => `\\${c}`)}%`;
  const where = q
    ? and(eq(video.ownerId, ownerId), or(ilike(video.title, pattern), ilike(video.summary, pattern)))
    : eq(video.ownerId, ownerId);
  return db.select().from(video).where(where).orderBy(desc(video.createdAt)).limit(500);
}
