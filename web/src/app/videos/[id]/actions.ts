"use server";

// The owner's edits on /videos/<id>. Every action re-checks the session and
// that the video belongs to the owner.
import { notFound, redirect } from "next/navigation";
import { InviteCreateRequest, VideoPatchRequest } from "@/lib/api/contract";
import { parseChaptersText } from "@/lib/chapters-text";
import { deleteComment } from "@/lib/comments";
import { createInvite, revokeInvite } from "@/lib/invites";
import { requireOwner } from "@/lib/owner-page";
import { dropLargeRenditions } from "@/lib/versions";
import { deleteVideo, findOwnedVideo, isVideoId, updateVideo } from "@/lib/videos";

const DAY = 24 * 60 * 60 * 1000;

function field(form: FormData, name: string): string {
  const value = form.get(name);
  return typeof value === "string" ? value : "";
}

async function ownedVideo(form: FormData) {
  const { deps, owner } = await requireOwner();
  const id = field(form, "id");
  if (!isVideoId(id)) notFound();
  const row = await findOwnedVideo(deps.db, owner.id, id);
  if (!row) notFound();
  return { deps, row };
}

function back(id: string, params: Record<string, string>): never {
  redirect(`/videos/${id}?${new URLSearchParams(params).toString()}`);
}

export async function saveDetails(form: FormData): Promise<void> {
  const { deps, row } = await ownedVideo(form);
  const chapters = parseChaptersText(field(form, "chapters"));
  if (!chapters.ok) back(row.id, { error: "chapters", line: String(chapters.line) });

  const patch: Record<string, unknown> = {
    title: field(form, "title"),
    summary: field(form, "summary"),
    chapters: chapters.chapters,
    access: field(form, "access"),
    allowDownload: form.get("allowDownload") === "on",
    allowComments: form.get("allowComments") === "on",
  };
  const expiry = field(form, "expiry");
  if (expiry === "never") patch.expiresAt = null;
  else if (/^\d+$/.test(expiry)) patch.expiresAt = new Date(deps.now().getTime() + Number(expiry) * DAY).toISOString();
  if (form.get("removePassword") === "on") patch.password = null;
  else if (field(form, "password")) patch.password = field(form, "password");

  const parsed = VideoPatchRequest.safeParse(patch);
  if (!parsed.success) {
    const issue = parsed.error.issues[0];
    back(row.id, { error: "invalid", field: String(issue?.path[0] ?? "") });
  }
  await updateVideo(deps, row, parsed.data);
  back(row.id, { notice: "saved" });
}

export async function addInvite(form: FormData): Promise<void> {
  const { deps, row } = await ownedVideo(form);
  const parsed = InviteCreateRequest.safeParse({ name: field(form, "name"), note: field(form, "note") });
  if (!parsed.success) back(row.id, { error: "invite" });
  await createInvite(deps.db, deps.config.mediaSecret, row, parsed.data);
  back(row.id, { notice: "invited" });
}

export async function removeInvite(form: FormData): Promise<void> {
  const { deps, row } = await ownedVideo(form);
  await revokeInvite(deps.db, row.id, field(form, "inviteId"), deps.now());
  back(row.id, { notice: "revoked" });
}

export async function removeComment(form: FormData): Promise<void> {
  const { deps, row } = await ownedVideo(form);
  const commentId = field(form, "commentId");
  if (isVideoId(commentId)) await deleteComment(deps.db, row.id, commentId, deps.now());
  back(row.id, { notice: "comment-deleted" });
}

export async function dropLarge(form: FormData): Promise<void> {
  const { deps, row } = await ownedVideo(form);
  const dropped = await dropLargeRenditions(deps, row, 2160);
  back(row.id, { notice: dropped.length ? "dropped" : "nothing-dropped" });
}

export async function removeVideo(form: FormData): Promise<void> {
  const { deps, row } = await ownedVideo(form);
  await deleteVideo(deps, row);
  redirect("/?deleted=1");
}
