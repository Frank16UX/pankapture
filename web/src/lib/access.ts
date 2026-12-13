// Who may watch a video (WEB-5). Pure: callers load the facts, this decides.
import type { ViewerClaims } from "./cookies";
import type { Video } from "./db/schema";

export type AccessDenial = "expired" | "invite-required" | "password-required";

export type AccessDecision =
  | { ok: true; asOwner: boolean; viewer: ViewerClaims | null }
  | { ok: false; reason: AccessDenial };

export interface AccessFacts {
  video: Pick<Video, "access" | "passwordHash" | "expiresAt">;
  /** The signed-in owner of this video. */
  isOwner: boolean;
  /** The verified viewer cookie for this video, if any. */
  viewer: ViewerClaims | null;
  /** The viewer's invite exists for this video and isn't revoked. */
  inviteValid: boolean;
  /** The current password's fingerprint, when the video has a password. */
  passwordFingerprint: string | null;
  now: Date;
}

export function decideAccess(facts: AccessFacts): AccessDecision {
  // The owner can always watch.
  if (facts.isOwner) return { ok: true, asOwner: true, viewer: facts.viewer };
  const { video, viewer } = facts;
  if (video.expiresAt && video.expiresAt.getTime() <= facts.now.getTime()) return { ok: false, reason: "expired" };
  if (video.access === "invited" && !(viewer?.i && facts.inviteValid)) return { ok: false, reason: "invite-required" };
  if (video.passwordHash && (!viewer?.p || viewer.p !== facts.passwordFingerprint)) {
    return { ok: false, reason: "password-required" };
  }
  return { ok: true, asOwner: false, viewer };
}

/** Link previews and the public cover only for videos anyone with the link can watch (WEB-8). */
export function isPublicLink(video: Pick<Video, "access" | "passwordHash" | "expiresAt">, now: Date): boolean {
  return video.access === "link" && !video.passwordHash && !(video.expiresAt && video.expiresAt.getTime() <= now.getTime());
}
