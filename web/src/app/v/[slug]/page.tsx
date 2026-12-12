import type { Metadata } from "next";
import Link from "next/link";
import { notFound } from "next/navigation";
import { WatchView } from "@/components/watch/WatchView";
import { isPublicLink } from "@/lib/access";
import { listVideoComments } from "@/lib/comments";
import { formatDate, formatTime, spokenTime } from "@/lib/format";
import { runtimeForPage } from "@/lib/runtime";
import { findVideoBySlug, videoUrl } from "@/lib/videos";
import { loadWatchState, viewerCommentJson, watchExtras } from "@/lib/watch";

type Params = { slug: string };
type Search = Record<string, string | string[] | undefined>;

function first(value: string | string[] | undefined): string | undefined {
  return Array.isArray(value) ? value[0] : value;
}

/** Link previews only for videos anyone with the link can watch (WEB-8). */
export async function generateMetadata({ params }: { params: Promise<Params> }): Promise<Metadata> {
  const { slug } = await params;
  const { deps } = await runtimeForPage();
  const row = await findVideoBySlug(deps.db, slug);
  if (!row || row.activeVersion === null || !isPublicLink(row, deps.now())) {
    return { title: "Video", referrer: "no-referrer" };
  }
  const url = videoUrl(deps.origin, row.slug);
  const image = { url: `${url}/cover`, width: 1920, height: 1080, alt: row.title };
  const description = row.summary.slice(0, 200) || undefined;
  return {
    title: row.title,
    description,
    referrer: "no-referrer",
    openGraph: { type: "video.other", title: row.title, description, url, images: [image] },
    twitter: { card: "summary_large_image", title: row.title, description, images: [image.url] },
  };
}

export default async function WatchPage({ params, searchParams }: { params: Promise<Params>; searchParams: Promise<Search> }) {
  const { slug } = await params;
  const search = await searchParams;
  const { deps, headers } = await runtimeForPage();
  const row = await findVideoBySlug(deps.db, slug);
  if (!row) notFound();
  const state = await loadWatchState(deps, row, headers);

  if (!state.decision.ok) {
    const reason = state.decision.reason;
    const error = first(search.error);
    return (
      <main className="page">
        <div className="gate">
          {reason === "expired" ? (
            <>
              <h1>This video has expired</h1>
              <p className="muted">The person who shared it set it to stop working after a while.</p>
            </>
          ) : null}
          {reason === "invite-required" ? (
            <>
              <h1>This video is for invited people</h1>
              <p className="muted">
                {first(search.invite) === "invalid"
                  ? "That personal link doesn't work any more. Ask the person who shared it for a new one."
                  : "Open it with the personal link you were sent."}
              </p>
            </>
          ) : null}
          {reason === "password-required" ? (
            <>
              <h1>Enter the password</h1>
              <p className="muted">This video is protected with a password.</p>
              <form className="stack" method="post" action={`/v/${row.slug}/unlock`}>
                <label>
                  Password
                  <input type="password" name="password" required autoComplete="current-password" autoFocus />
                </label>
                {error === "password" ? (
                  <p className="error" role="alert">
                    That password isn&rsquo;t right.
                  </p>
                ) : null}
                {error === "limit" ? (
                  <p className="error" role="alert">
                    Too many tries. Wait 15 minutes and try again.
                  </p>
                ) : null}
                <div className="row">
                  <button type="submit" className="primary">
                    Watch
                  </button>
                </div>
              </form>
            </>
          ) : null}
        </div>
      </main>
    );
  }

  const isOwner = state.owner !== null;
  const [extras, comments] = await Promise.all([watchExtras(deps, row), listVideoComments(deps.db, row.id)]);
  const viewerId = isOwner ? "owner" : (state.viewer?.w ?? null);
  const lockedName = state.owner?.name ?? state.invite?.name ?? null;

  return (
    <main className="page stack">
      <header className="stack" style={{ gap: 6 }}>
        <div className="row" style={{ justifyContent: "space-between" }}>
          <h1>{row.title}</h1>
          {isOwner ? <Link href={`/videos/${row.id}`}>Edit</Link> : null}
        </div>
        <p className="meta-line">
          <span>{formatDate(row.createdAt)}</span>
          <span aria-label={spokenTime(row.duration)}>{formatTime(row.duration)}</span>
        </p>
      </header>
      {row.activeVersion === null ? (
        <div className="player-frame">
          <div className="player-message" role="status">
            Still processing. Check back in a few minutes.
          </div>
        </div>
      ) : (
        <WatchView
          slug={row.slug}
          title={row.title}
          summary={row.summary}
          duration={row.duration}
          extras={extras}
          allowComments={row.allowComments}
          comments={comments.map((c) => viewerCommentJson(c, viewerId))}
          isOwner={isOwner}
          lockedName={lockedName}
        />
      )}
    </main>
  );
}
