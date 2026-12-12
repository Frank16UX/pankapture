import type { Auth } from "./auth";
import type { Db } from "./db";
import type { AppConfig } from "./env";
import type { MediaBucket } from "./media/store";
import type { UploadSigner } from "./media/uploads";

/** Everything a request handler needs. Built per request (runtime.ts) or by tests. */
export interface Deps {
  db: Db;
  media: MediaBucket;
  config: AppConfig;
  auth: Auth;
  signer: UploadSigner;
  /** The site's public origin, for links (`https://share.example.com`). */
  origin: string;
  now: () => Date;
  /** Work that may finish after the response (Worker `ctx.waitUntil`). */
  waitUntil: (work: Promise<unknown>) => void;
}
