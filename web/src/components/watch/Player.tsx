"use client";

// The video player (WEB-4): Vidstack's default layout with hls.js bundled
// (never fetched from a CDN), Auto plus each quality, 1.2× by default, ±5 s
// skips, captions from the HLS subtitles group, chapters on the scrubber,
// scrub previews and the PRD's keyboard map.
import "@vidstack/react/player/styles/default/theme.css";
import "@vidstack/react/player/styles/default/layouts/video.css";

import {
  isHLSProvider,
  MediaPlayer,
  MediaProvider,
  Poster,
  Track,
  type MediaKeyShortcuts,
  type MediaPlayerInstance,
  type MediaProviderAdapter,
} from "@vidstack/react";
import { DefaultVideoLayout, defaultLayoutIcons } from "@vidstack/react/player/layouts/default";
import { useEffect, useState, type RefObject } from "react";
import { createPortal } from "react-dom";

export const PLAYBACK_RATES = [0.8, 1, 1.2, 1.5, 1.75, 2];
export const DEFAULT_RATE = 1.2;

function nextRate(current: number, direction: 1 | -1): number {
  if (direction > 0) return PLAYBACK_RATES.find((r) => r > current + 0.001) ?? PLAYBACK_RATES.at(-1)!;
  return [...PLAYBACK_RATES].reverse().find((r) => r < current - 0.001) ?? PLAYBACK_RATES[0]!;
}

// The defaults already match the PRD (Space/K, J/L and arrows, F, M, C);
// < and > step through the menu's speeds so they stay within 0.8–2×.
const KEY_SHORTCUTS: MediaKeyShortcuts = {
  speedUp: {
    keys: ">",
    onKeyDown: ({ event, player, remote }) => remote.changePlaybackRate(nextRate(player.playbackRate, 1), event),
  },
  slowDown: {
    keys: "<",
    onKeyDown: ({ event, player, remote }) => remote.changePlaybackRate(nextRate(player.playbackRate, -1), event),
  },
};

function onProviderChange(provider: MediaProviderAdapter | null) {
  if (isHLSProvider(provider)) {
    // Bundled with the site: no third-party scripts (CSP 'self').
    provider.library = () => import("hls.js");
    provider.config = { capLevelToPlayerSize: true, maxBufferLength: 30 };
  }
}

/** Comment times drawn on the scrubber; the Comments tab is the accessible list. */
function ScrubberMarks({ player, times, duration }: { player: RefObject<MediaPlayerInstance | null>; times: number[]; duration: number }) {
  const [slider, setSlider] = useState<Element | null>(null);
  useEffect(() => {
    const root = player.current?.el;
    if (!root) return;
    const find = () => setSlider(root.querySelector("[data-media-time-slider]"));
    find();
    const observer = new MutationObserver(find);
    observer.observe(root, { childList: true, subtree: true });
    return () => observer.disconnect();
  }, [player]);
  if (!slider || duration <= 0 || times.length === 0) return null;
  return createPortal(
    <span className="comment-marks" aria-hidden="true">
      {times.map((t, i) => (
        <span key={i} className="comment-mark" style={{ left: `${Math.min(100, (t / duration) * 100)}%` }} />
      ))}
    </span>,
    slider,
  );
}

export interface PlayerProps {
  player: RefObject<MediaPlayerInstance | null>;
  title: string;
  poster: string;
  duration: number;
  base: string | null;
  error: string | null;
  chapters: boolean;
  thumbnails: boolean;
  download: { url: string; filename: string } | null;
  commentTimes: number[];
  onTime: (seconds: number) => void;
  onReady: () => void;
}

export function Player(props: PlayerProps) {
  const { player, base } = props;
  return (
    <div className="player-frame">
      {base ? (
        <MediaPlayer
          ref={player}
          title={props.title}
          src={{ src: `${base}master.m3u8`, type: "application/x-mpegurl" }}
          playbackRate={DEFAULT_RATE}
          playsInline
          keyTarget="document"
          keyShortcuts={KEY_SHORTCUTS}
          load="eager"
          posterLoad="eager"
          streamType="on-demand"
          onProviderChange={onProviderChange}
          onTimeUpdate={(detail) => props.onTime(detail.currentTime)}
          onCanPlay={props.onReady}
          style={{ width: "100%", height: "100%" }}
        >
          <MediaProvider>
            <Poster className="vds-poster" src={props.poster} alt="" />
            {props.chapters ? <Track kind="chapters" src={`${base}chapters.vtt`} lang="en" label="Chapters" default /> : null}
          </MediaProvider>
          <DefaultVideoLayout
            icons={defaultLayoutIcons}
            thumbnails={props.thumbnails ? `${base}previews/thumbnails.vtt` : undefined}
            playbackRates={PLAYBACK_RATES}
            seekStep={5}
            download={props.download ?? undefined}
            colorScheme="system"
          />
          <ScrubberMarks player={player} times={props.commentTimes} duration={props.duration} />
        </MediaPlayer>
      ) : (
        <>
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img className="poster-fallback" src={props.poster} alt="" />
          <div className="player-message" role="status">
            {props.error ?? "Loading…"}
          </div>
        </>
      )}
    </div>
  );
}
