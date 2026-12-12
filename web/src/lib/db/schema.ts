// The data model (SHARING.md §8). One schema and one set of migrations
// (drizzle/) serve PGlite locally and in tests, and Neon in production.
import { sql } from "drizzle-orm";
import {
  bigint,
  boolean,
  doublePrecision,
  index,
  integer,
  jsonb,
  pgTable,
  primaryKey,
  text,
  timestamp,
  uniqueIndex,
  type AnyPgColumn,
} from "drizzle-orm/pg-core";

const createdAt = () => timestamp("created_at", { withTimezone: true }).defaultNow().notNull();
const updatedAt = () =>
  timestamp("updated_at", { withTimezone: true })
    .defaultNow()
    .$onUpdate(() => new Date())
    .notNull();

// ---------------------------------------------------------------------------
// Better Auth (owner sign-in). Field names follow Better Auth's core schema.

export const user = pgTable("user", {
  id: text("id").primaryKey(),
  name: text("name").notNull(),
  email: text("email").notNull().unique(),
  emailVerified: boolean("email_verified").default(false).notNull(),
  image: text("image"),
  createdAt: createdAt(),
  updatedAt: updatedAt(),
});

export const session = pgTable(
  "session",
  {
    id: text("id").primaryKey(),
    expiresAt: timestamp("expires_at", { withTimezone: true }).notNull(),
    token: text("token").notNull().unique(),
    createdAt: createdAt(),
    updatedAt: updatedAt(),
    ipAddress: text("ip_address"),
    userAgent: text("user_agent"),
    userId: text("user_id")
      .notNull()
      .references(() => user.id, { onDelete: "cascade" }),
  },
  (t) => [index("session_user_id_idx").on(t.userId)],
);

export const account = pgTable(
  "account",
  {
    id: text("id").primaryKey(),
    accountId: text("account_id").notNull(),
    providerId: text("provider_id").notNull(),
    userId: text("user_id")
      .notNull()
      .references(() => user.id, { onDelete: "cascade" }),
    accessToken: text("access_token"),
    refreshToken: text("refresh_token"),
    idToken: text("id_token"),
    accessTokenExpiresAt: timestamp("access_token_expires_at", { withTimezone: true }),
    refreshTokenExpiresAt: timestamp("refresh_token_expires_at", { withTimezone: true }),
    scope: text("scope"),
    password: text("password"),
    createdAt: createdAt(),
    updatedAt: updatedAt(),
  },
  (t) => [index("account_user_id_idx").on(t.userId)],
);

export const verification = pgTable(
  "verification",
  {
    id: text("id").primaryKey(),
    identifier: text("identifier").notNull(),
    value: text("value").notNull(),
    expiresAt: timestamp("expires_at", { withTimezone: true }).notNull(),
    createdAt: createdAt(),
    updatedAt: updatedAt(),
  },
  (t) => [index("verification_identifier_idx").on(t.identifier)],
);

/** Better Auth's rate limiter (sign-in attempts), kept in the database so it holds across Worker isolates. */
export const authRateLimit = pgTable("auth_rate_limit", {
  id: text("id").primaryKey(),
  key: text("key").notNull().unique(),
  count: integer("count").notNull(),
  lastRequest: bigint("last_request", { mode: "number" }).notNull(),
});

// ---------------------------------------------------------------------------
// Sharing

/** A Mac signed in to the site (SH-1). Only the token's SHA-256 is stored. */
export const device = pgTable(
  "device",
  {
    id: text("id").primaryKey(),
    userId: text("user_id")
      .notNull()
      .references(() => user.id, { onDelete: "cascade" }),
    name: text("name").notNull(),
    tokenHash: text("token_hash").notNull(),
    createdAt: createdAt(),
    lastUsedAt: timestamp("last_used_at", { withTimezone: true }),
    revokedAt: timestamp("revoked_at", { withTimezone: true }),
  },
  (t) => [uniqueIndex("device_token_hash_idx").on(t.tokenHash), index("device_user_id_idx").on(t.userId)],
);

export type VideoAccess = "link" | "invited";

export const video = pgTable(
  "video",
  {
    id: text("id").primaryKey(),
    slug: text("slug").notNull(),
    ownerId: text("owner_id")
      .notNull()
      .references(() => user.id, { onDelete: "cascade" }),
    title: text("title").notNull(),
    summary: text("summary").notNull().default(""),
    /** Seconds, of the edited video. */
    duration: doublePrecision("duration").notNull(),
    width: integer("width").notNull(),
    height: integer("height").notNull(),
    access: text("access").$type<VideoAccess>().notNull().default("link"),
    /** `pbkdf2-sha256$<iterations>$<salt>$<hash>`, or null without a password. */
    passwordHash: text("password_hash"),
    expiresAt: timestamp("expires_at", { withTimezone: true }),
    allowDownload: boolean("allow_download").notNull().default(false),
    allowComments: boolean("allow_comments").notNull().default(true),
    /** The version number viewers get; null until the first one is playable. */
    activeVersion: integer("active_version"),
    createdAt: createdAt(),
    updatedAt: updatedAt(),
  },
  (t) => [uniqueIndex("video_slug_idx").on(t.slug), index("video_owner_created_idx").on(t.ownerId, t.createdAt)],
);

export type VersionStatus = "uploading" | "ready" | "retired";

export interface Chapter {
  /** Seconds from the start of the edited video. */
  start: number;
  title: string;
  description: string;
}

export interface CaptionTrack {
  language: string;
  label: string;
  /** Relative to the version's prefix, e.g. `captions/en.vtt`. */
  path: string;
}

/** One upload of a video (SH-5: sharing again makes version v+1 under a new prefix). */
export const version = pgTable(
  "version",
  {
    id: text("id").primaryKey(),
    videoId: text("video_id")
      .notNull()
      .references(() => video.id, { onDelete: "cascade" }),
    number: integer("number").notNull(),
    status: text("status").$type<VersionStatus>().notNull().default("uploading"),
    chapters: jsonb("chapters").$type<Chapter[]>().notNull().default(sql`'[]'::jsonb`),
    captions: jsonb("captions").$type<CaptionTrack[]>().notNull().default(sql`'[]'::jsonb`),
    createdAt: createdAt(),
    readyAt: timestamp("ready_at", { withTimezone: true }),
    retiredAt: timestamp("retired_at", { withTimezone: true }),
    /** Set once the retired version's files are deleted from R2. */
    purgedAt: timestamp("purged_at", { withTimezone: true }),
  },
  (t) => [uniqueIndex("version_video_number_idx").on(t.videoId, t.number)],
);

/** One quality level of a version (1080p, 720p…), named by the frame's shorter side. */
export const rendition = pgTable(
  "rendition",
  {
    versionId: text("version_id")
      .notNull()
      .references(() => version.id, { onDelete: "cascade" }),
    name: text("name").notNull(),
    width: integer("width").notNull(),
    height: integer("height").notNull(),
    frameRate: doublePrecision("frame_rate").notNull(),
    bandwidth: integer("bandwidth").notNull(),
    averageBandwidth: integer("average_bandwidth").notNull(),
    codecs: text("codecs").notNull(),
    /** Media playlist path, relative to the version's prefix. */
    playlist: text("playlist").notNull(),
    segments: integer("segments").notNull(),
    ready: boolean("ready").notNull().default(false),
  },
  (t) => [primaryKey({ columns: [t.versionId, t.name] })],
);

/** Every file of a version's manifest; `uploadedAt` is set once R2 holds it at the declared size. */
export const uploadFile = pgTable(
  "upload_file",
  {
    versionId: text("version_id")
      .notNull()
      .references(() => version.id, { onDelete: "cascade" }),
    path: text("path").notNull(),
    /** The rendition the file belongs to (its first path component), or null for shared files. */
    rendition: text("rendition"),
    size: bigint("size", { mode: "number" }).notNull(),
    sha256: text("sha256").notNull(),
    uploadedAt: timestamp("uploaded_at", { withTimezone: true }),
  },
  (t) => [primaryKey({ columns: [t.versionId, t.path] })],
);

/** A personal link for an invited viewer (WEB-5). Only the token's SHA-256 is stored. */
export const invite = pgTable(
  "invite",
  {
    id: text("id").primaryKey(),
    videoId: text("video_id")
      .notNull()
      .references(() => video.id, { onDelete: "cascade" }),
    name: text("name").notNull(),
    note: text("note").notNull().default(""),
    tokenHash: text("token_hash").notNull(),
    createdAt: createdAt(),
    revokedAt: timestamp("revoked_at", { withTimezone: true }),
  },
  (t) => [uniqueIndex("invite_token_hash_idx").on(t.tokenHash), index("invite_video_idx").on(t.videoId)],
);

/** A comment pinned to a moment (WEB-6). Replies go one level deep. */
export const comment = pgTable(
  "comment",
  {
    id: text("id").primaryKey(),
    videoId: text("video_id")
      .notNull()
      .references(() => video.id, { onDelete: "cascade" }),
    /** The version number it was written on (SH-5). */
    version: integer("version").notNull(),
    parentId: text("parent_id").references((): AnyPgColumn => comment.id, { onDelete: "cascade" }),
    authorName: text("author_name").notNull(),
    inviteId: text("invite_id").references(() => invite.id, { onDelete: "set null" }),
    isOwner: boolean("is_owner").notNull().default(false),
    /** Seconds into the video. */
    time: doublePrecision("time").notNull(),
    body: text("body").notNull(),
    viewerId: text("viewer_id"),
    createdAt: createdAt(),
    deletedAt: timestamp("deleted_at", { withTimezone: true }),
  },
  (t) => [index("comment_video_created_idx").on(t.videoId, t.createdAt), index("comment_created_idx").on(t.createdAt)],
);

/** Fixed-window counters for password attempts, comments and device sign-ins. */
export const rateLimit = pgTable(
  "rate_limit",
  {
    bucket: text("bucket").notNull(),
    key: text("key").notNull(),
    windowStart: timestamp("window_start", { withTimezone: true }).notNull(),
    count: integer("count").notNull().default(0),
  },
  (t) => [primaryKey({ columns: [t.bucket, t.key, t.windowStart] })],
);

export type User = typeof user.$inferSelect;
export type Device = typeof device.$inferSelect;
export type Video = typeof video.$inferSelect;
export type Version = typeof version.$inferSelect;
export type Rendition = typeof rendition.$inferSelect;
export type UploadFile = typeof uploadFile.$inferSelect;
export type Invite = typeof invite.$inferSelect;
export type Comment = typeof comment.$inferSelect;
