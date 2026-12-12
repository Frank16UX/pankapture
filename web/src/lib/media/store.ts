// The part of an R2 bucket the site uses. The Worker's `MEDIA` binding fits
// it; tests use MemoryBucket (memory.ts).

export interface MediaRange {
  offset: number;
  length: number;
}

export interface MediaObject {
  key: string;
  size: number;
  httpEtag: string;
}

export interface MediaObjectBody extends MediaObject {
  body: ReadableStream<Uint8Array>;
}

export interface MediaListResult {
  objects: { key: string; size: number }[];
  truncated: boolean;
  cursor?: string;
}

export interface MediaBucket {
  head(key: string): Promise<MediaObject | null>;
  get(key: string, options?: { range?: MediaRange }): Promise<MediaObjectBody | null>;
  put(
    key: string,
    value: ReadableStream | ArrayBuffer | Uint8Array | string,
    options?: { httpMetadata?: { contentType?: string } },
  ): Promise<MediaObject | null>;
  delete(keys: string | string[]): Promise<void>;
  list(options: { prefix: string; cursor?: string; limit?: number }): Promise<MediaListResult>;
}

/** `videos/<videoId>/<version>/<path>` (SHARING.md §8). */
export function mediaKey(videoId: string, version: number, path: string): string {
  return `videos/${videoId}/${version}/${path}`;
}

export function videoPrefix(videoId: string): string {
  return `videos/${videoId}/`;
}

export function versionPrefix(videoId: string, version: number): string {
  return `videos/${videoId}/${version}/`;
}

/** Deletes every object under a prefix, 1,000 keys per call. Returns how many. */
export async function deletePrefix(bucket: MediaBucket, prefix: string): Promise<number> {
  let deleted = 0;
  let cursor: string | undefined;
  do {
    const page = await bucket.list({ prefix, limit: 1000, ...(cursor ? { cursor } : {}) });
    const keys = page.objects.map((o) => o.key);
    if (keys.length > 0) {
      await bucket.delete(keys);
      deleted += keys.length;
    }
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor);
  return deleted;
}

/** Deletes the given keys, 1,000 per call. */
export async function deleteKeys(bucket: MediaBucket, keys: string[]): Promise<void> {
  for (let i = 0; i < keys.length; i += 1000) await bucket.delete(keys.slice(i, i + 1000));
}
