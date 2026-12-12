// Playlists the media gate generates (SHARING.md §7). The Mac writes each
// version's media playlist; the Worker writes the master playlist from the
// versions marked ready, so a version appears only once all its files are in.
import type { CaptionTrack, Chapter } from "../db/schema";

export interface PlaylistRendition {
  name: string;
  width: number;
  height: number;
  frameRate: number;
  bandwidth: number;
  averageBandwidth: number;
  codecs: string;
  playlist: string;
}

/** The shorter side, which names a version ("1080p" for 1920×1080 and for 1080×1920). */
export function shortSide(r: { width: number; height: number }): number {
  return Math.min(r.width, r.height);
}

/**
 * The version that makes a video playable: 1080p, or the largest one at or
 * below 1080p, or (if every one is bigger) the smallest.
 */
export function targetRendition<T extends { width: number; height: number }>(renditions: T[]): T | null {
  const sorted = [...renditions].sort((a, b) => shortSide(b) - shortSide(a));
  return sorted.find((r) => shortSide(r) <= 1080) ?? sorted.at(-1) ?? null;
}

function quoted(value: string): string {
  return `"${value.replace(/["\r\n]/g, "")}"`;
}

export function captionPlaylistPath(language: string): string {
  return `captions/${language}.m3u8`;
}

export function masterPlaylist(renditions: PlaylistRendition[], captions: CaptionTrack[]): string {
  const lines = ["#EXTM3U", "#EXT-X-VERSION:6", "#EXT-X-INDEPENDENT-SEGMENTS"];
  const hasSubtitles = captions.length > 0;
  captions.forEach((track, index) => {
    lines.push(
      `#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME=${quoted(track.label)},LANGUAGE=${quoted(track.language)},` +
        `DEFAULT=NO,AUTOSELECT=${index === 0 ? "YES" : "NO"},FORCED=NO,URI=${quoted(captionPlaylistPath(track.language))}`,
    );
  });
  // The variant players start with comes first: the one that made the video playable.
  const first = targetRendition(renditions);
  const ordered = [...renditions].sort((a, b) => {
    if (a === first) return -1;
    if (b === first) return 1;
    return b.bandwidth - a.bandwidth;
  });
  for (const r of ordered) {
    const attributes = [
      `BANDWIDTH=${Math.round(r.bandwidth)}`,
      `AVERAGE-BANDWIDTH=${Math.round(r.averageBandwidth)}`,
      `RESOLUTION=${r.width}x${r.height}`,
      `CODECS=${quoted(r.codecs)}`,
      `FRAME-RATE=${r.frameRate.toFixed(3)}`,
    ];
    if (hasSubtitles) attributes.push(`SUBTITLES="subs"`);
    lines.push(`#EXT-X-STREAM-INF:${attributes.join(",")}`, r.playlist);
  }
  return `${lines.join("\n")}\n`;
}

/** A one-segment WebVTT playlist, so captions also show in iPhone fullscreen. */
export function subtitlesPlaylist(vttFileName: string, duration: number): string {
  const seconds = Math.max(duration, 0.001);
  return [
    "#EXTM3U",
    "#EXT-X-VERSION:3",
    `#EXT-X-TARGETDURATION:${Math.ceil(seconds)}`,
    "#EXT-X-MEDIA-SEQUENCE:0",
    "#EXT-X-PLAYLIST-TYPE:VOD",
    `#EXTINF:${seconds.toFixed(3)},`,
    vttFileName,
    "#EXT-X-ENDLIST",
    "",
  ].join("\n");
}

function vttTime(seconds: number): string {
  const ms = Math.max(0, Math.round(seconds * 1000));
  const h = Math.floor(ms / 3_600_000);
  const m = Math.floor((ms % 3_600_000) / 60_000);
  const s = Math.floor((ms % 60_000) / 1000);
  const rest = ms % 1000;
  return `${String(h).padStart(2, "0")}:${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}.${String(rest).padStart(3, "0")}`;
}

/** WebVTT chapters from the stored chapters (they can be edited on the site). */
export function chaptersVtt(chapters: Chapter[], duration: number): string {
  const sorted = [...chapters].sort((a, b) => a.start - b.start).filter((c) => c.start < duration);
  const cues = sorted.map((chapter, i) => {
    const end = sorted[i + 1]?.start ?? duration;
    const title = chapter.title.replace(/-->/g, "→").replace(/[\r\n]+/g, " ");
    return `${i + 1}\n${vttTime(chapter.start)} --> ${vttTime(end)}\n${title}`;
  });
  return `WEBVTT\n\n${cues.join("\n\n")}\n`;
}
