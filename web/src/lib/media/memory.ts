// An in-memory stand-in for the R2 binding, for tests.
import type { MediaBucket, MediaListResult, MediaObject, MediaObjectBody, MediaRange } from "./store";

type Bytes = Uint8Array<ArrayBuffer>;

async function toBytes(value: ReadableStream | ArrayBuffer | Uint8Array | string): Promise<Bytes> {
  if (typeof value === "string") return new TextEncoder().encode(value);
  if (value instanceof Uint8Array) return new Uint8Array(value);
  if (value instanceof ArrayBuffer) return new Uint8Array(value.slice(0));
  return new Uint8Array(await new Response(value).arrayBuffer());
}

export class MemoryBucket implements MediaBucket {
  readonly objects = new Map<string, Bytes>();
  private etags = new Map<string, string>();
  private counter = 0;

  private meta(key: string, bytes: Uint8Array): MediaObject {
    return { key, size: bytes.length, httpEtag: this.etags.get(key) ?? '""' };
  }

  async head(key: string): Promise<MediaObject | null> {
    const bytes = this.objects.get(key);
    return bytes ? this.meta(key, bytes) : null;
  }

  async get(key: string, options?: { range?: MediaRange }): Promise<MediaObjectBody | null> {
    const bytes = this.objects.get(key);
    if (!bytes) return null;
    const range = options?.range;
    const slice = range ? bytes.slice(range.offset, range.offset + range.length) : bytes;
    return { ...this.meta(key, bytes), body: new Response(slice).body! };
  }

  async put(key: string, value: ReadableStream | ArrayBuffer | Uint8Array | string): Promise<MediaObject> {
    const bytes = await toBytes(value);
    this.objects.set(key, bytes);
    this.etags.set(key, `"${++this.counter}"`);
    return this.meta(key, bytes);
  }

  async delete(keys: string | string[]): Promise<void> {
    for (const key of Array.isArray(keys) ? keys : [keys]) {
      this.objects.delete(key);
      this.etags.delete(key);
    }
  }

  async list(options: { prefix: string; cursor?: string; limit?: number }): Promise<MediaListResult> {
    const keys = [...this.objects.keys()].filter((k) => k.startsWith(options.prefix)).sort();
    const start = options.cursor ? Number(options.cursor) : 0;
    const limit = options.limit ?? 1000;
    const page = keys.slice(start, start + limit);
    const truncated = start + limit < keys.length;
    return {
      objects: page.map((key) => ({ key, size: this.objects.get(key)!.length })),
      truncated,
      ...(truncated ? { cursor: String(start + limit) } : {}),
    };
  }
}
