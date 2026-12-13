// The owner edits chapters as plain lines: "1:05 Title | optional description".
import type { Chapter } from "./db/schema";
import { formatTime } from "./format";

export function chaptersToText(chapters: Chapter[]): string {
  return chapters
    .map((c) => `${formatTime(c.start)} ${c.title}${c.description ? ` | ${c.description}` : ""}`)
    .join("\n");
}

const LINE = /^(?:(\d+):)?(\d{1,2}):(\d{2})(?:\.(\d+))?\s+(.+)$/;

export type ParsedChapters =
  | { ok: true; chapters: { start: number; title: string; description: string }[] }
  | { ok: false; line: number; text: string };

export function parseChaptersText(text: string): ParsedChapters {
  const chapters: { start: number; title: string; description: string }[] = [];
  const lines = text.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const raw = lines[i]!.trim();
    if (!raw) continue;
    const match = LINE.exec(raw);
    if (!match) return { ok: false, line: i + 1, text: raw };
    const [, h, m, s, frac, rest] = match;
    const start = Number(h ?? 0) * 3600 + Number(m) * 60 + Number(s) + (frac ? Number(`0.${frac}`) : 0);
    const bar = rest!.indexOf(" | ");
    const title = (bar === -1 ? rest! : rest!.slice(0, bar)).trim();
    const description = bar === -1 ? "" : rest!.slice(bar + 3).trim();
    if (!title) return { ok: false, line: i + 1, text: raw };
    chapters.push({ start, title, description });
  }
  return { ok: true, chapters };
}
