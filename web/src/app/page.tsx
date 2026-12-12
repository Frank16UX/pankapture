import type { Metadata } from "next";
import Link from "next/link";
import { SignOutButton } from "@/components/SignInForm";
import { commentCounts } from "@/lib/comments";
import { formatDate, formatTime, whoCanWatch } from "@/lib/format";
import { requireOwner } from "@/lib/owner-page";
import { listOwnerVideos } from "@/lib/videos";

export const metadata: Metadata = { title: "Videos" };

export default async function VideosPage({ searchParams }: { searchParams: Promise<{ q?: string | string[] }> }) {
  const { deps, owner } = await requireOwner();
  const raw = (await searchParams).q;
  const query = (Array.isArray(raw) ? raw[0] : raw)?.slice(0, 100) ?? "";
  const videos = await listOwnerVideos(deps.db, owner.id, query);
  const counts = await commentCounts(
    deps.db,
    videos.map((v) => v.id),
  );
  const now = deps.now();

  return (
    <main className="page stack">
      <header className="topbar">
        <h1>Videos</h1>
        <SignOutButton />
      </header>

      <form role="search" className="row" action="/" method="get">
        <label className="visually-hidden" htmlFor="q">
          Search videos
        </label>
        <input id="q" type="search" name="q" defaultValue={query} placeholder="Search titles and summaries" style={{ maxWidth: 360 }} />
        <button type="submit">Search</button>
        {query ? <Link href="/">Clear</Link> : null}
      </form>

      {videos.length === 0 ? (
        <p className="muted">
          {query ? "No videos match." : "Nothing shared yet. Use Share Online in Pankapture on your Mac."}
        </p>
      ) : (
        <ul className="video-grid">
          {videos.map((row) => {
            const comments = counts.get(row.id) ?? 0;
            return (
              <li key={row.id} className="video-card">
                <Link href={`/videos/${row.id}`}>
                  <div className="thumb">
                    {row.activeVersion !== null ? (
                      // Covers come through the access-checked cover route.
                      // eslint-disable-next-line @next/next/no-img-element
                      <img src={`/v/${row.slug}/cover`} alt="" loading="lazy" />
                    ) : null}
                    <span className="duration">{formatTime(row.duration)}</span>
                  </div>
                  <span className="video-title">{row.title}</span>
                  <span className="meta-line">
                    <span>{formatDate(row.createdAt)}</span>
                    <span>{whoCanWatch(row, now)}</span>
                    {row.activeVersion === null ? <span className="badge">Processing</span> : null}
                    {comments > 0 ? <span>{comments === 1 ? "1 comment" : `${comments} comments`}</span> : null}
                  </span>
                </Link>
              </li>
            );
          })}
        </ul>
      )}
    </main>
  );
}
