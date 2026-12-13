import type { Metadata } from "next";
import Link from "next/link";
import { notFound } from "next/navigation";
import { ConfirmSubmit } from "@/components/ConfirmSubmit";
import { CopyButton } from "@/components/CopyButton";
import { chaptersToText } from "@/lib/chapters-text";
import { listVideoComments } from "@/lib/comments";
import { formatDate, formatDateTime, formatTime, whoCanWatch } from "@/lib/format";
import { inviteJson, listInvites } from "@/lib/invites";
import { shortSide } from "@/lib/media/playlist";
import { requireOwner } from "@/lib/owner-page";
import { liveRenditions } from "@/lib/versions";
import { currentChapters, findOwnedVideo, isVideoId, versionsOf, videoUrl } from "@/lib/videos";
import { addInvite, dropLarge, removeComment, removeInvite, removeVideo, saveDetails } from "./actions";

export const metadata: Metadata = { title: "Edit video" };

const NOTICES: Record<string, string> = {
  saved: "Saved.",
  invited: "Invite added. Send the person their link.",
  revoked: "Invite revoked. That link no longer opens the video.",
  "comment-deleted": "Comment deleted.",
  dropped: "4K versions deleted.",
  "nothing-dropped": "There was nothing to drop: every version needs one smaller rendition to stay playable.",
};

function errorText(params: Record<string, string | undefined>): string | null {
  switch (params.error) {
    case "chapters":
      return `Chapter line ${params.line ?? "?"} should look like "1:05 Title" or "1:05 Title | description".`;
    case "invalid":
      return params.field === "password"
        ? "Passwords need at least 4 characters."
        : `Check the ${params.field || "form"} field and try again.`;
    case "invite":
      return "Give the invite a name (up to 100 characters).";
    default:
      return null;
  }
}

type Params = { id: string };
type Search = Record<string, string | string[] | undefined>;

export default async function EditVideoPage({ params, searchParams }: { params: Promise<Params>; searchParams: Promise<Search> }) {
  const { deps, owner } = await requireOwner();
  const { id } = await params;
  if (!isVideoId(id)) notFound();
  const row = await findOwnedVideo(deps.db, owner.id, id);
  if (!row) notFound();

  const search = Object.fromEntries(
    Object.entries(await searchParams).map(([k, v]) => [k, Array.isArray(v) ? v[0] : v]),
  ) as Record<string, string | undefined>;
  const notice = search.notice ? NOTICES[search.notice] : undefined;
  const error = errorText(search);

  const [versions, invites, comments, renditions] = await Promise.all([
    versionsOf(deps.db, row.id),
    listInvites(deps.db, row.id),
    listVideoComments(deps.db, row.id),
    liveRenditions(deps, row.id),
  ]);
  const inviteRows = await Promise.all(invites.map((i) => inviteJson(deps.config.mediaSecret, deps.origin, row, i)));
  const chapters = currentChapters(row, versions);
  const watchUrl = videoUrl(deps.origin, row.slug);
  const active = renditions.filter((r) => r.number === row.activeVersion).map((r) => r.rendition);
  const hasLarge = renditions.some((r) => shortSide(r.rendition) >= 2160);
  const uploading = versions.find((v) => v.status === "uploading");
  const now = deps.now();
  const byId = new Map(comments.map((c) => [c.id, c]));

  return (
    <main className="page stack">
      <header className="topbar">
        <Link href="/">← Videos</Link>
        <a className="button" href={`/v/${row.slug}`}>
          Open watch page
        </a>
      </header>

      <div className="stack" style={{ gap: 6 }}>
        <h1>{row.title}</h1>
        <p className="meta-line">
          <span>{formatDate(row.createdAt)}</span>
          <span>{formatTime(row.duration)}</span>
          <span>{whoCanWatch(row, now)}</span>
        </p>
      </div>

      {notice ? (
        <p className="notice" role="status">
          {notice}
        </p>
      ) : null}
      {error ? (
        <p className="notice error" role="alert">
          {error}
        </p>
      ) : null}

      <div className="edit-grid">
        <div className="stack">
          <section className="card stack" aria-labelledby="link-heading">
            <h2 id="link-heading">Link</h2>
            <p className="mono">{watchUrl}</p>
            <div className="row">
              <CopyButton text={watchUrl} />
            </div>
            <p className="small muted">
              {row.activeVersion === null
                ? "Still processing: the link works once 1080p (or the largest smaller version) has uploaded."
                : `Version ${row.activeVersion} is live${active.length ? ` (${active.map((r) => r.name).join(", ")})` : ""}.`}
              {uploading ? ` Version ${uploading.number} is uploading.` : ""}
            </p>
            {hasLarge ? (
              <form action={dropLarge} className="row">
                <input type="hidden" name="id" value={row.id} />
                <ConfirmSubmit
                  label="Drop 4K"
                  confirmLabel="Delete 4K versions"
                  question="Delete the 2160p files to save storage?"
                />
              </form>
            ) : null}
          </section>

          <form action={saveDetails} className="card stack" aria-labelledby="details-heading">
            <h2 id="details-heading">Details</h2>
            <input type="hidden" name="id" value={row.id} />
            <label>
              Title
              <input type="text" name="title" defaultValue={row.title} required maxLength={200} />
            </label>
            <label>
              Summary
              <textarea name="summary" defaultValue={row.summary} rows={4} maxLength={5000} />
            </label>
            <label>
              Chapters
              <textarea
                name="chapters"
                defaultValue={chaptersToText(chapters)}
                rows={6}
                className="mono"
                aria-describedby="chapters-help"
              />
            </label>
            <p id="chapters-help" className="small muted">
              One per line: <span className="mono">1:05 Title | optional description</span>
            </p>

            <fieldset className="stack">
              <legend>Who can watch</legend>
              <label className="check">
                <input type="radio" name="access" value="link" defaultChecked={row.access === "link"} />
                Anyone with the link
              </label>
              <label className="check">
                <input type="radio" name="access" value="invited" defaultChecked={row.access === "invited"} />
                Invited people only
              </label>
              <label>
                {row.passwordHash ? "New password (leave empty to keep the current one)" : "Password (optional)"}
                <input type="password" name="password" autoComplete="new-password" minLength={4} maxLength={256} />
              </label>
              {row.passwordHash ? (
                <label className="check">
                  <input type="checkbox" name="removePassword" />
                  Remove the password
                </label>
              ) : null}
              <label>
                Expires
                <select name="expiry" defaultValue="keep">
                  <option value="keep">
                    {row.expiresAt ? `Keep (${formatDateTime(row.expiresAt)})` : "Keep (never)"}
                  </option>
                  <option value="never">Never</option>
                  <option value="1">In 1 day</option>
                  <option value="7">In 7 days</option>
                  <option value="30">In 30 days</option>
                  <option value="90">In 90 days</option>
                </select>
              </label>
            </fieldset>

            <label className="check">
              <input type="checkbox" name="allowComments" defaultChecked={row.allowComments} />
              Allow comments
            </label>
            <label className="check">
              <input type="checkbox" name="allowDownload" defaultChecked={row.allowDownload} />
              Allow downloads
            </label>
            <div className="row">
              <button type="submit" className="primary">
                Save
              </button>
            </div>
          </form>
        </div>

        <div className="stack">
          <section className="card stack" aria-labelledby="invites-heading">
            <h2 id="invites-heading">Invites</h2>
            <p className="small muted">
              Each invite is a personal link. It opens the video even when only invited people can watch, and comments
              show the person&rsquo;s name.
            </p>
            {inviteRows.length ? (
              <ul className="invite-list">
                {inviteRows.map((inv) => (
                  <li key={inv.id}>
                    <span>
                      <strong>{inv.name}</strong>
                      {inv.note ? <span className="muted"> · {inv.note}</span> : null}
                      {inv.revoked ? <span className="badge">Revoked</span> : null}
                    </span>
                    {inv.revoked ? null : (
                      <span className="row">
                        <CopyButton text={inv.url} label={`Copy ${inv.name}'s link`} />
                        <form action={removeInvite}>
                          <input type="hidden" name="id" value={row.id} />
                          <input type="hidden" name="inviteId" value={inv.id} />
                          <button type="submit" className="danger">
                            Revoke
                          </button>
                        </form>
                      </span>
                    )}
                  </li>
                ))}
              </ul>
            ) : (
              <p className="muted">No invites yet.</p>
            )}
            <form action={addInvite} className="stack">
              <input type="hidden" name="id" value={row.id} />
              <label>
                Name
                <input type="text" name="name" required maxLength={100} />
              </label>
              <label>
                Note (only you see it)
                <input type="text" name="note" maxLength={500} />
              </label>
              <div className="row">
                <button type="submit">Add invite</button>
              </div>
            </form>
          </section>

          <section className="card stack" aria-labelledby="comments-heading">
            <h2 id="comments-heading">Comments</h2>
            {comments.length === 0 ? <p className="muted">No comments.</p> : null}
            <ul className="comments">
              {comments.map((c) => (
                <li key={c.id} className="comment">
                  <span className="comment-head">
                    <span className="author">{c.authorName}</span>
                    <a className="time-pin" href={`/v/${row.slug}#t=${Math.floor(c.time)}`}>
                      {formatTime(c.time)}
                    </a>
                    <span className="muted">{formatDateTime(c.createdAt)}</span>
                    {c.parentId ? (
                      <span className="muted">reply to {byId.get(c.parentId)?.authorName ?? "a comment"}</span>
                    ) : null}
                  </span>
                  <p className="comment-body">{c.body}</p>
                  <form action={removeComment}>
                    <input type="hidden" name="id" value={row.id} />
                    <input type="hidden" name="commentId" value={c.id} />
                    <button type="submit" className="link danger">
                      Delete<span className="visually-hidden"> comment by {c.authorName}</span>
                    </button>
                  </form>
                </li>
              ))}
            </ul>
          </section>

          <section className="card stack" aria-labelledby="delete-heading">
            <h2 id="delete-heading">Delete</h2>
            <p className="small muted">Deletes the video, its files, invites and comments. This can&rsquo;t be undone.</p>
            <form action={removeVideo} className="row">
              <input type="hidden" name="id" value={row.id} />
              <ConfirmSubmit label="Delete video" confirmLabel="Delete forever" question="Delete this video?" />
            </form>
          </section>
        </div>
      </div>
    </main>
  );
}
