// The app's API, version 1 (SHARING.md §6). Request schemas validate input;
// response schemas describe output and check the shared fixtures in
// test/fixtures/api/, which the Swift client decodes too (ADR-55).
import { z } from "zod";

export const API_VERSION = "1";

const isoDate = z.iso.datetime({ offset: true });

/** A path inside a version's folder: `1080p/00001.m4s`, `captions/en.vtt`. */
export const RelativePath = z
  .string()
  .min(1)
  .max(200)
  .regex(/^[A-Za-z0-9][A-Za-z0-9._-]*(\/[A-Za-z0-9][A-Za-z0-9._-]*)*$/, "Use letters, digits, '.', '_', '-' and '/' only.")
  .refine((p) => !p.split("/").some((part) => part === "." || part === ".."), "No '.' or '..' parts.");

export const RenditionName = z.string().regex(/^\d{3,4}p$/, "Name versions by the frame's shorter side, like 1080p.");

export const ChapterInput = z.strictObject({
  start: z.number().min(0).max(86_400),
  title: z.string().trim().min(1).max(200),
  description: z.string().trim().max(500).default(""),
});

const Title = z.string().trim().min(1).max(200);
const Summary = z.string().trim().max(5000);
const Access = z.enum(["link", "invited"]);
const VideoPassword = z.string().min(4).max(256);

// ---------------------------------------------------------------------------
// Requests

export const DeviceCreateRequest = z.strictObject({
  email: z.email().max(320),
  password: z.string().min(1).max(256),
  deviceName: z.string().trim().min(1).max(100),
});

export const VideoCreateRequest = z.strictObject({
  title: Title,
  summary: Summary.default(""),
  duration: z.number().positive().max(86_400),
  width: z.int().min(16).max(16_384),
  height: z.int().min(16).max(16_384),
  access: Access.default("link"),
  password: VideoPassword.nullable().default(null),
  expiresAt: isoDate.nullable().default(null),
  allowDownload: z.boolean().default(false),
  allowComments: z.boolean().default(true),
});

export const VideoPatchRequest = z.strictObject({
  title: Title.optional(),
  summary: Summary.optional(),
  chapters: z.array(ChapterInput).max(100).optional(),
  access: Access.optional(),
  /** A new password, or null to remove it. */
  password: VideoPassword.nullable().optional(),
  expiresAt: isoDate.nullable().optional(),
  allowDownload: z.boolean().optional(),
  allowComments: z.boolean().optional(),
});

export const MAX_MANIFEST_FILES = 20_000;
export const UPLOAD_BATCH = 200;

/** Files the server writes itself; a manifest may not upload them. */
const GENERATED = /^(master\.m3u8|captions\/[^/]+\.m3u8)$/;

export const ManifestRequest = z
  .strictObject({
    renditions: z
      .array(
        z.strictObject({
          name: RenditionName,
          width: z.int().min(16).max(16_384),
          height: z.int().min(16).max(16_384),
          frameRate: z.number().positive().max(240),
          bandwidth: z.int().positive().max(200_000_000),
          averageBandwidth: z.int().positive().max(200_000_000),
          codecs: z.string().regex(/^[A-Za-z0-9.,]{1,100}$/),
          playlist: RelativePath,
          segments: z.int().min(1).max(100_000),
        }),
      )
      .min(1)
      .max(8),
    captions: z
      .array(
        z.strictObject({
          language: z.string().regex(/^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$/),
          label: z.string().trim().min(1).max(50),
          path: RelativePath,
        }),
      )
      .max(20)
      .default([]),
    chapters: z.array(ChapterInput).max(100).default([]),
    files: z
      .array(
        z.strictObject({
          path: RelativePath,
          size: z.int().min(0).max(20_000_000_000),
          sha256: z.string().regex(/^[0-9a-f]{64}$/, "Lowercase hex SHA-256."),
        }),
      )
      .min(1)
      .max(MAX_MANIFEST_FILES),
  })
  .superRefine((m, ctx) => {
    const paths = new Set<string>();
    m.files.forEach((f, i) => {
      if (paths.has(f.path)) ctx.addIssue({ code: "custom", path: ["files", i, "path"], message: "Listed twice." });
      if (GENERATED.test(f.path)) ctx.addIssue({ code: "custom", path: ["files", i, "path"], message: "The server writes this file." });
      paths.add(f.path);
    });
    const names = new Set<string>();
    m.renditions.forEach((r, i) => {
      if (names.has(r.name)) ctx.addIssue({ code: "custom", path: ["renditions", i, "name"], message: "Listed twice." });
      names.add(r.name);
      if (!r.playlist.startsWith(`${r.name}/`) || !paths.has(r.playlist)) {
        ctx.addIssue({ code: "custom", path: ["renditions", i, "playlist"], message: `Must be a file under ${r.name}/ in files.` });
      }
    });
    m.files.forEach((f, i) => {
      const first = f.path.split("/")[0]!;
      if (/^\d{3,4}p$/.test(first) && !names.has(first)) {
        ctx.addIssue({ code: "custom", path: ["files", i, "path"], message: `No version named ${first}.` });
      }
    });
    m.captions.forEach((c, i) => {
      if (!paths.has(c.path)) ctx.addIssue({ code: "custom", path: ["captions", i, "path"], message: "Must be in files." });
    });
  });

export const PathsRequest = z.strictObject({ paths: z.array(RelativePath).min(1).max(UPLOAD_BATCH) });

export const CompleteRequest = z.strictObject({ paths: z.array(RelativePath).max(2000) });

export const InviteCreateRequest = z.strictObject({
  name: z.string().trim().min(1).max(100),
  note: z.string().trim().max(500).default(""),
});

// ---------------------------------------------------------------------------
// Responses

export const Chapter = z.strictObject({ start: z.number(), title: z.string(), description: z.string() });

export const Video = z.strictObject({
  id: z.string(),
  slug: z.string(),
  url: z.string(),
  title: z.string(),
  summary: z.string(),
  duration: z.number(),
  width: z.number(),
  height: z.number(),
  access: Access,
  hasPassword: z.boolean(),
  expiresAt: isoDate.nullable(),
  allowDownload: z.boolean(),
  allowComments: z.boolean(),
  /** "processing" until a version is playable. */
  status: z.enum(["processing", "ready"]),
  activeVersion: z.number().nullable(),
  latestVersion: z.number().nullable(),
  chapters: z.array(Chapter),
  createdAt: isoDate,
  updatedAt: isoDate,
});

export const VideoResponse = z.strictObject({ video: Video });

export const DeviceCreateResponse = z.strictObject({
  device: z.strictObject({ id: z.string(), name: z.string(), createdAt: isoDate }),
  /** Shown once; the server keeps only its SHA-256. */
  token: z.string(),
});

export const Upload = z.strictObject({
  path: z.string(),
  url: z.string(),
  method: z.literal("PUT"),
  headers: z.record(z.string(), z.string()),
  expiresAt: isoDate,
});

export const VersionCreateResponse = z.strictObject({
  version: z.number(),
  status: z.enum(["uploading", "ready", "retired"]),
  uploads: z.array(Upload),
  /** Files still without an upload URL: ask for them with /uploads. */
  remaining: z.number(),
});

export const UploadsResponse = z.strictObject({ uploads: z.array(Upload) });

export const CompleteResponse = z.strictObject({
  version: z.number(),
  status: z.enum(["uploading", "ready", "retired"]),
  /** Whether viewers get this version now. */
  active: z.boolean(),
  renditions: z.array(z.strictObject({ name: z.string(), ready: z.boolean() })),
  uploaded: z.number(),
  total: z.number(),
  rejected: z.array(z.strictObject({ path: z.string(), reason: z.enum(["unknown_path", "missing", "size_mismatch"]) })),
});

export const Invite = z.strictObject({
  id: z.string(),
  name: z.string(),
  note: z.string(),
  url: z.string(),
  createdAt: isoDate,
  revoked: z.boolean(),
});

export const InviteResponse = z.strictObject({ invite: Invite });

export const Comment = z.strictObject({
  id: z.string(),
  videoId: z.string(),
  version: z.number(),
  parentId: z.string().nullable(),
  authorName: z.string(),
  isOwner: z.boolean(),
  invited: z.boolean(),
  time: z.number(),
  body: z.string(),
  createdAt: isoDate,
});

export const CommentsResponse = z.strictObject({
  comments: z.array(Comment),
  /** Pass as `since` next time to get only newer comments. */
  serverTime: isoDate,
});

export const ErrorResponse = z.strictObject({
  error: z.strictObject({
    code: z.string(),
    message: z.string(),
    issues: z.array(z.strictObject({ path: z.string(), message: z.string() })).optional(),
  }),
});

export type VideoJson = z.infer<typeof Video>;
export type UploadJson = z.infer<typeof Upload>;
export type CompleteJson = z.infer<typeof CompleteResponse>;
export type InviteJson = z.infer<typeof Invite>;
export type CommentJson = z.infer<typeof Comment>;
export type Manifest = z.infer<typeof ManifestRequest>;
export type VideoCreateInput = z.infer<typeof VideoCreateRequest>;
export type VideoPatchInput = z.infer<typeof VideoPatchRequest>;
