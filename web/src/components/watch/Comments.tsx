"use client";

// Comments (WEB-6): pinned to a moment, one level of replies, plain text.
import { useEffect, useRef, useState, type SubmitEvent } from "react";
import { formatDateTime, formatTime, spokenTime } from "@/lib/format";
import type { ViewerComment } from "@/lib/watch";

const MAX = 2000;
const NAME_KEY = "pankapture.commentName";

interface Props {
  slug: string;
  comments: ViewerComment[];
  allowComments: boolean;
  isOwner: boolean;
  lockedName: string | null;
  currentTime: number;
  onSeek: (seconds: number) => void;
  onChanged: (comments: ViewerComment[]) => void;
}

async function errorMessage(response: Response): Promise<string> {
  try {
    const body = (await response.json()) as { error?: { message?: string } };
    if (body.error?.message) return body.error.message;
  } catch {
    // Fall through to the generic message.
  }
  return "Couldn't post that. Try again.";
}

function CommentForm(props: {
  slug: string;
  parentId: string | null;
  lockedName: string | null;
  time: number;
  label: string;
  onPosted: () => Promise<void>;
  onCancel?: () => void;
}) {
  const [body, setBody] = useState("");
  const nameField = useRef<HTMLInputElement>(null);
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const fieldId = `comment-${props.parentId ?? "new"}`;

  // The name typed last time, filled in after hydration.
  useEffect(() => {
    if (nameField.current && !nameField.current.value) nameField.current.value = localStorage.getItem(NAME_KEY) ?? "";
  }, []);

  async function submit(event: SubmitEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!body.trim()) return;
    const name = nameField.current?.value.trim() ?? "";
    setBusy(true);
    setError("");
    const response = await fetch(`/api/watch/${props.slug}/comments`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: props.lockedName ?? name, body, time: props.time, parentId: props.parentId }),
    });
    setBusy(false);
    if (!response.ok) {
      setError(await errorMessage(response));
      return;
    }
    if (!props.lockedName && name) localStorage.setItem(NAME_KEY, name);
    setBody("");
    await props.onPosted();
  }

  return (
    <form className="stack" style={{ gap: 8 }} onSubmit={submit}>
      {props.lockedName ? null : (
        <label>
          Your name
          <input ref={nameField} type="text" maxLength={80} required autoComplete="name" />
        </label>
      )}
      <label htmlFor={fieldId}>{props.label}</label>
      <textarea
        id={fieldId}
        value={body}
        onChange={(e) => setBody(e.target.value.slice(0, MAX))}
        rows={3}
        maxLength={MAX}
        required
        aria-describedby={`${fieldId}-count`}
      />
      <div className="row" style={{ justifyContent: "space-between" }}>
        <span id={`${fieldId}-count`} className="small muted">
          {body.length} / {MAX}
        </span>
        <span className="row">
          {props.onCancel ? (
            <button type="button" onClick={props.onCancel}>
              Cancel
            </button>
          ) : null}
          <button type="submit" className="primary" disabled={busy || !body.trim()}>
            {busy ? "Posting…" : props.parentId ? "Reply" : "Comment"}
          </button>
        </span>
      </div>
      {error ? (
        <p className="error" role="alert">
          {error}
        </p>
      ) : null}
    </form>
  );
}

export function Comments(props: Props) {
  const [replyTo, setReplyTo] = useState<string | null>(null);
  const [error, setError] = useState("");

  async function reload() {
    const response = await fetch(`/api/watch/${props.slug}/comments`, { cache: "no-store" });
    if (response.ok) props.onChanged(((await response.json()) as { comments: ViewerComment[] }).comments);
  }

  async function remove(id: string) {
    setError("");
    const response = await fetch(`/api/watch/${props.slug}/comments/${id}`, { method: "DELETE" });
    if (!response.ok) setError("Couldn't delete that comment.");
    await reload();
  }

  const top = props.comments.filter((c) => !c.parentId).sort((a, b) => a.time - b.time || a.createdAt.localeCompare(b.createdAt));
  const replies = (id: string) =>
    props.comments.filter((c) => c.parentId === id).sort((a, b) => a.createdAt.localeCompare(b.createdAt));

  const renderOne = (c: ViewerComment, isReply: boolean) => (
    <div className="comment">
      <span className="comment-head">
        <span className="author">{c.authorName}</span>
        {c.isOwner ? <span className="badge">Owner</span> : null}
        {!isReply ? (
          <button type="button" className="link time-pin" onClick={() => props.onSeek(c.time)} aria-label={`Jump to ${spokenTime(c.time)}`}>
            {formatTime(c.time)}
          </button>
        ) : null}
        <span className="muted">{formatDateTime(c.createdAt)}</span>
      </span>
      <p className="comment-body">{c.body}</p>
      <span className="row small">
        {!isReply && props.allowComments ? (
          <button type="button" className="link" onClick={() => setReplyTo(replyTo === c.id ? null : c.id)}>
            Reply<span className="visually-hidden"> to {c.authorName}</span>
          </button>
        ) : null}
        {props.isOwner ? (
          <button type="button" className="link danger" onClick={() => remove(c.id)}>
            Delete<span className="visually-hidden"> comment by {c.authorName}</span>
          </button>
        ) : null}
      </span>
    </div>
  );

  return (
    <div className="stack">
      {props.allowComments ? (
        <CommentForm
          slug={props.slug}
          parentId={null}
          lockedName={props.lockedName}
          time={props.currentTime}
          label={`Comment at ${formatTime(props.currentTime)}`}
          onPosted={reload}
        />
      ) : (
        <p className="muted small">Comments are off for this video.</p>
      )}
      {error ? (
        <p className="error" role="alert">
          {error}
        </p>
      ) : null}
      {top.length === 0 ? <p className="muted">No comments yet.</p> : null}
      <ul className="comments" aria-label="Comments">
        {top.map((c) => (
          <li key={c.id}>
            {renderOne(c, false)}
            {replies(c.id).length || replyTo === c.id ? (
              <ul className="replies" aria-label={`Replies to ${c.authorName}`}>
                {replies(c.id).map((r) => (
                  <li key={r.id}>{renderOne(r, true)}</li>
                ))}
                {replyTo === c.id ? (
                  <li>
                    <CommentForm
                      slug={props.slug}
                      parentId={c.id}
                      lockedName={props.lockedName}
                      time={c.time}
                      label={`Reply to ${c.authorName}`}
                      onPosted={async () => {
                        setReplyTo(null);
                        await reload();
                      }}
                      onCancel={() => setReplyTo(null)}
                    />
                  </li>
                ) : null}
              </ul>
            ) : null}
          </li>
        ))}
      </ul>
    </div>
  );
}
