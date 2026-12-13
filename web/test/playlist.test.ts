import { describe, expect, it } from "vitest";
import { chaptersVtt, masterPlaylist, subtitlesPlaylist, targetRendition } from "@/lib/media/playlist";
import { parseRange } from "@/lib/media/range";

const rendition = (name: string, width: number, height: number, bandwidth: number) => ({
  name,
  width,
  height,
  frameRate: 29.97,
  bandwidth,
  averageBandwidth: Math.round(bandwidth * 0.75),
  codecs: "avc1.640028,mp4a.40.2",
  playlist: `${name}/index.m3u8`,
});

describe("target rendition", () => {
  it("is 1080p, or the largest at or below it, or the smallest", () => {
    const r2160 = rendition("2160p", 3840, 2160, 18e6);
    const r1080 = rendition("1080p", 1920, 1080, 3.7e6);
    const r720 = rendition("720p", 1280, 720, 1.7e6);
    expect(targetRendition([r2160, r720, r1080])).toBe(r1080);
    expect(targetRendition([r2160, r720])).toBe(r720);
    expect(targetRendition([r2160, rendition("1440p", 2560, 1440, 6.6e6)])!.name).toBe("1440p");
    // Portrait: the shorter side names the version.
    expect(targetRendition([rendition("1080p", 1080, 1920, 3.7e6), rendition("1440p", 1440, 2560, 6.6e6)])!.name).toBe("1080p");
    expect(targetRendition([])).toBeNull();
  });
});

describe("master playlist", () => {
  const master = masterPlaylist(
    [rendition("720p", 1280, 720, 1_700_000), rendition("2160p", 3840, 2160, 18_000_000), rendition("1080p", 1920, 1080, 3_700_000)],
    [
      { language: "en", label: "English", path: "captions/en.vtt" },
      { language: "es-419", label: "Español", path: "captions/es-419.vtt" },
    ],
  );
  const lines = master.trim().split("\n");

  it("has the header and a subtitles group", () => {
    expect(lines.slice(0, 3)).toEqual(["#EXTM3U", "#EXT-X-VERSION:6", "#EXT-X-INDEPENDENT-SEGMENTS"]);
    expect(master).toContain(
      '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=YES,FORCED=NO,URI="captions/en.m3u8"',
    );
    expect(master).toContain('LANGUAGE="es-419"');
    expect(master).toContain('URI="captions/es-419.m3u8"');
  });

  it("lists every version with bandwidth, resolution, codecs and frame rate, target first", () => {
    const streams = lines.filter((l) => l.startsWith("#EXT-X-STREAM-INF"));
    expect(streams).toHaveLength(3);
    expect(streams[0]).toBe(
      '#EXT-X-STREAM-INF:BANDWIDTH=3700000,AVERAGE-BANDWIDTH=2775000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",FRAME-RATE=29.970,SUBTITLES="subs"',
    );
    const uris = lines.filter((l) => !l.startsWith("#"));
    expect(uris).toEqual(["1080p/index.m3u8", "2160p/index.m3u8", "720p/index.m3u8"]);
  });

  it("leaves out the subtitles group when there are no captions", () => {
    const plain = masterPlaylist([rendition("720p", 1280, 720, 1e6)], []);
    expect(plain).not.toContain("SUBTITLES");
  });
});

describe("subtitles playlist", () => {
  it("is one WebVTT segment covering the whole video", () => {
    expect(subtitlesPlaylist("en.vtt", 125.5)).toBe(
      "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:126\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:125.500,\nen.vtt\n#EXT-X-ENDLIST\n",
    );
  });
});

describe("chapters VTT", () => {
  it("writes cues from each chapter to the next, sorted, ending at the duration", () => {
    const vtt = chaptersVtt(
      [
        { start: 65, title: "Second --> part", description: "" },
        { start: 0, title: "Intro", description: "Hello" },
      ],
      3725.25,
    );
    expect(vtt).toBe("WEBVTT\n\n1\n00:00:00.000 --> 00:01:05.000\nIntro\n\n2\n00:01:05.000 --> 01:02:05.250\nSecond → part\n");
  });
});

describe("byte ranges", () => {
  it("parses the forms players send", () => {
    expect(parseRange(null, 1000)).toBeNull();
    expect(parseRange("bytes=0-99", 1000)).toEqual({ start: 0, end: 99 });
    expect(parseRange("bytes=900-", 1000)).toEqual({ start: 900, end: 999 });
    expect(parseRange("bytes=-100", 1000)).toEqual({ start: 900, end: 999 });
    expect(parseRange("bytes=0-5000", 1000)).toEqual({ start: 0, end: 999 });
    expect(parseRange("bytes=-5000", 1000)).toEqual({ start: 0, end: 999 });
  });

  it("reports unsatisfiable ranges and ignores what it doesn't support", () => {
    expect(parseRange("bytes=1000-", 1000)).toBe("unsatisfiable");
    expect(parseRange("bytes=-0", 1000)).toBe("unsatisfiable");
    expect(parseRange("bytes=0-1", 0)).toBe("unsatisfiable");
    expect(parseRange("bytes=0-1,5-6", 1000)).toBeNull();
    expect(parseRange("items=0-1", 1000)).toBeNull();
    expect(parseRange("bytes=50-10", 1000)).toBeNull();
  });
});
