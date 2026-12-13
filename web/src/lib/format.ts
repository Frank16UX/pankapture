// Display helpers shared by server and client components.
import type { Video } from "./db/schema";

/** The owner's short description of who can open a video. */
export function whoCanWatch(row: Pick<Video, "access" | "passwordHash" | "expiresAt">, now: Date): string {
  if (row.expiresAt && row.expiresAt.getTime() <= now.getTime()) return "Expired";
  const parts = [row.access === "invited" ? "Invited people only" : "Anyone with the link"];
  if (row.passwordHash) parts.push("password");
  if (row.expiresAt) parts.push(`until ${formatDate(row.expiresAt)}`);
  return parts.join(", ");
}

/** 75.4 → "1:15", 3725 → "1:02:05". */
export function formatTime(seconds: number): string {
  const total = Math.max(0, Math.floor(seconds));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  const ss = String(s).padStart(2, "0");
  return h > 0 ? `${h}:${String(m).padStart(2, "0")}:${ss}` : `${m}:${ss}`;
}

/** Spoken form for accessible names: "1 minute 15 seconds". */
export function spokenTime(seconds: number): string {
  const total = Math.max(0, Math.floor(seconds));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  const parts: string[] = [];
  if (h) parts.push(`${h} hour${h === 1 ? "" : "s"}`);
  if (m) parts.push(`${m} minute${m === 1 ? "" : "s"}`);
  if (s || parts.length === 0) parts.push(`${s} second${s === 1 ? "" : "s"}`);
  return parts.join(" ");
}

export function formatDate(date: Date | string): string {
  return new Intl.DateTimeFormat("en", { dateStyle: "medium" }).format(new Date(date));
}

export function formatDateTime(date: Date | string): string {
  return new Intl.DateTimeFormat("en", { dateStyle: "medium", timeStyle: "short" }).format(new Date(date));
}
