"use client";

// The playable watch page (WEB-3): player, summary, and Chapters /
// Transcript / Comments beside it (stacked on phones).
import type { MediaPlayerInstance } from "@vidstack/react";
import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore, type KeyboardEvent } from "react";
import { formatTime, spokenTime } from "@/lib/format";
import type { ViewerComment, WatchExtras } from "@/lib/watch";
import { Comments } from "./Comments";
import { Player } from "./Player";

interface Sentence {
  start: number;
  end: number;
  text: string;
}

interface Session {
  version: number;
  base: string;
  renewInSeconds: number;
}

export interface WatchViewProps {
  slug: string;
  title: string;
  summary: string;
  duration: number;
  extras: WatchExtras;
  allowComments: boolean;
  comments: ViewerComment[];
  isOwner: boolean;
  lockedName: string | null;
}

type Tab = "chapters" | "transcript" | "comments";

const WIDE_KEY = "pankapture.wide";
const STORAGE_EVENT = "pankapture-storage";

function subscribeStorage(onChange: () => void): () => void {
  window.addEventListener("storage", onChange);
  window.addEventListener(STORAGE_EVENT, onChange);
  return () => {
    window.removeEventListener("storage", onChange);
    window.removeEventListener(STORAGE_EVENT, onChange);
  };
}

/** Wide mode is remembered on this device; the server always renders the default. */
function useWideMode(): [boolean, (wide: boolean) => void] {
  const wide = useSyncExternalStore(
    subscribeStorage,
    () => localStorage.getItem(WIDE_KEY) === "1",
    () => false,
  );
  const setWide = useCallback((next: boolean) => {
    localStorage.setItem(WIDE_KEY, next ? "1" : "0");
    window.dispatchEvent(new Event(STORAGE_EVENT));
  }, []);
  return [wide, setWide];
}

/** Accepts {sentences:[…]}, {segments:[…]} or a bare array of {start, end, text}. */
function parseTranscript(data: unknown): Sentence[] {
  const list = Array.isArray(data)
    ? data
    : data && typeof data === "object"
      ? ((data as { sentences?: unknown }).sentences ?? (data as { segments?: unknown }).segments)
      : null;
  if (!Array.isArray(list)) return [];
  return list
    .filter(
      (s): s is Sentence =>
        !!s && typeof s === "object" && typeof s.start === "number" && typeof s.text === "string" && s.text.trim() !== "",
    )
    .map((s) => ({ start: s.start, end: typeof s.end === "number" ? s.end : s.start, text: s.text.trim() }))
    .sort((a, b) => a.start - b.start);
}

function currentIndex(starts: number[], time: number): number {
  let index = -1;
  for (let i = 0; i < starts.length; i++) {
    if (starts[i]! <= time + 0.05) index = i;
    else break;
  }
  return index;
}

export function WatchView(props: WatchViewProps) {
  const { slug, extras } = props;
  const player = useRef<MediaPlayerInstance>(null);
  const [session, setSession] = useState<Session | null>(null);
  const [sessionError, setSessionError] = useState<string | null>(null);
  const [time, setTime] = useState(0);
  const [comments, setComments] = useState(props.comments);
  const [transcript, setTranscript] = useState<Sentence[] | null>(null);
  const [wide, setWide] = useWideMode();
  const pendingSeek = useRef<number | null>(null);
  const transcriptPanel = useRef<HTMLDivElement>(null);
  const versionRef = useRef<number | null>(null);

  const tabs = useMemo(() => {
    const list: { id: Tab; label: string }[] = [];
    if (extras.chapters.length) list.push({ id: "chapters", label: "Chapters" });
    if (extras.transcript) list.push({ id: "transcript", label: "Transcript" });
    list.push({ id: "comments", label: `Comments${comments.length ? ` (${comments.length})` : ""}` });
    return list;
  }, [extras.chapters.length, extras.transcript, comments.length]);
  const [tab, setTab] = useState<Tab>(tabs[0]!.id);

  // The media cookie: asked for now and renewed while the page stays open.
  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | undefined;
    let stopped = false;
    async function open() {
      try {
        const response = await fetch(`/api/watch/${slug}/session`, {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(versionRef.current ? { version: versionRef.current } : {}),
        });
        if (stopped) return;
        if (!response.ok) {
          setSessionError(response.status === 409 ? "Still processing. Check back in a few minutes." : "This video can't be played right now.");
          return;
        }
        const next = (await response.json()) as Session;
        versionRef.current = next.version;
        setSession((current) => (current?.base === next.base ? current : next));
        timer = setTimeout(open, Math.max(60, next.renewInSeconds) * 1000);
      } catch {
        if (!stopped) timer = setTimeout(open, 15_000);
      }
    }
    void open();
    return () => {
      stopped = true;
      if (timer) clearTimeout(timer);
    };
  }, [slug]);

  useEffect(() => {
    const match = /^#t=(\d+(?:\.\d+)?)$/.exec(window.location.hash);
    if (match) pendingSeek.current = Number(match[1]);
  }, []);

  useEffect(() => {
    if (!extras.transcript || !session || transcript) return;
    let cancelled = false;
    fetch(`${session.base}transcript.json`)
      .then((r) => (r.ok ? r.json() : null))
      .then((data: unknown) => {
        if (!cancelled) setTranscript(parseTranscript(data));
      })
      .catch(() => {
        if (!cancelled) setTranscript([]);
      });
    return () => {
      cancelled = true;
    };
  }, [extras.transcript, session, transcript]);

  const seek = useCallback((seconds: number) => {
    const instance = player.current;
    if (!instance) {
      pendingSeek.current = seconds;
      return;
    }
    instance.currentTime = seconds;
    setTime(seconds);
  }, []);

  const onReady = useCallback(() => {
    if (pendingSeek.current !== null && player.current) {
      player.current.currentTime = pendingSeek.current;
      setTime(pendingSeek.current);
      pendingSeek.current = null;
    }
  }, []);

  const chapterIndex = currentIndex(
    extras.chapters.map((c) => c.start),
    time,
  );
  const sentenceIndex = transcript
    ? currentIndex(
        transcript.map((s) => s.start),
        time,
      )
    : -1;

  // The transcript follows playback.
  useEffect(() => {
    const panel = transcriptPanel.current;
    if (tab !== "transcript" || !panel || sentenceIndex < 0) return;
    const line = panel.querySelector<HTMLElement>(`[data-index="${sentenceIndex}"]`);
    if (!line) return;
    const top = line.offsetTop;
    if (top < panel.scrollTop || top + line.offsetHeight > panel.scrollTop + panel.clientHeight) {
      panel.scrollTop = Math.max(0, top - panel.clientHeight / 3);
    }
  }, [sentenceIndex, tab]);

  function onTabKey(event: KeyboardEvent<HTMLDivElement>) {
    const index = tabs.findIndex((t) => t.id === tab);
    let next = -1;
    if (event.key === "ArrowRight") next = (index + 1) % tabs.length;
    else if (event.key === "ArrowLeft") next = (index - 1 + tabs.length) % tabs.length;
    else if (event.key === "Home") next = 0;
    else if (event.key === "End") next = tabs.length - 1;
    if (next < 0) return;
    event.preventDefault();
    event.stopPropagation();
    setTab(tabs[next]!.id);
    document.getElementById(`tab-${tabs[next]!.id}`)?.focus();
  }

  const download =
    extras.download && session ? { url: `${session.base}download.mp4`, filename: `${props.title}.mp4` } : null;

  return (
    <div className="watch" data-wide={wide}>
      <div className="watch-main">
        <Player
          player={player}
          title={props.title}
          poster={`/v/${slug}/cover`}
          duration={props.duration}
          base={session?.base ?? null}
          error={sessionError}
          chapters={extras.chapters.length > 0}
          thumbnails={extras.thumbnails}
          download={download}
          commentTimes={comments.filter((c) => !c.parentId).map((c) => c.time)}
          onTime={setTime}
          onReady={onReady}
        />
        <div className="row" style={{ justifyContent: "space-between" }}>
          <span className="row">
            {download ? (
              <a className="button" href={download.url} download={download.filename}>
                Download
              </a>
            ) : null}
          </span>
          <button
            type="button"
            className="wide-toggle"
            aria-pressed={wide}
            onClick={() => setWide(!wide)}
          >
            {wide ? "Default view" : "Wide view"}
          </button>
        </div>
      </div>

      <aside className="watch-side" aria-label="About this video">
        {props.summary ? <p className="summary">{props.summary}</p> : null}

        <div className="tabs" role="tablist" aria-label="Chapters, transcript and comments" onKeyDown={onTabKey}>
          {tabs.map((t) => (
            <button
              key={t.id}
              id={`tab-${t.id}`}
              type="button"
              role="tab"
              aria-selected={tab === t.id}
              aria-controls={`panel-${t.id}`}
              tabIndex={tab === t.id ? 0 : -1}
              onClick={() => setTab(t.id)}
            >
              {t.label}
            </button>
          ))}
        </div>

        {tab === "chapters" ? (
          <div id="panel-chapters" role="tabpanel" aria-labelledby="tab-chapters" className="tab-panel">
            <ol className="jump-list">
              {extras.chapters.map((c, i) => (
                <li key={`${c.start}-${i}`}>
                  <button type="button" aria-current={i === chapterIndex} onClick={() => seek(c.start)}>
                    <span className="time" aria-label={spokenTime(c.start)}>
                      {formatTime(c.start)}
                    </span>
                    <span>
                      {c.title}
                      {c.description ? <span className="chapter-description">{c.description}</span> : null}
                    </span>
                  </button>
                </li>
              ))}
            </ol>
          </div>
        ) : null}

        {tab === "transcript" ? (
          <div
            id="panel-transcript"
            role="tabpanel"
            aria-labelledby="tab-transcript"
            className="tab-panel"
            ref={transcriptPanel}
            style={{ position: "relative" }}
          >
            {transcript === null ? <p className="muted">Loading the transcript…</p> : null}
            {transcript?.length === 0 ? <p className="muted">No transcript.</p> : null}
            <ol className="jump-list">
              {transcript?.map((s, i) => (
                <li key={`${s.start}-${i}`} data-index={i}>
                  <button type="button" aria-current={i === sentenceIndex} onClick={() => seek(s.start)}>
                    <span className="time" aria-label={spokenTime(s.start)}>
                      {formatTime(s.start)}
                    </span>
                    <span>{s.text}</span>
                  </button>
                </li>
              ))}
            </ol>
          </div>
        ) : null}

        {tab === "comments" ? (
          <div id="panel-comments" role="tabpanel" aria-labelledby="tab-comments" className="tab-panel">
            <Comments
              slug={slug}
              comments={comments}
              allowComments={props.allowComments}
              isOwner={props.isOwner}
              lockedName={props.lockedName}
              currentTime={time}
              onSeek={seek}
              onChanged={setComments}
            />
          </div>
        ) : null}
      </aside>
    </div>
  );
}
