// Builds a request's dependencies from the Worker context: bindings, secrets,
// the database and the auth instance. Locally, `next dev` gets the same
// bindings from wrangler (initOpenNextCloudflareForDev in next.config.ts).
import { getCloudflareContext } from "@opennextjs/cloudflare";
import { headers } from "next/headers";
import { createAuth } from "./auth";
import { openDb } from "./db";
import type { Deps } from "./deps";
import { ConfigError, readConfig, type DevSecrets, type RawEnv } from "./env";
import type { MediaBucket } from "./media/store";
import { localSigner, r2Signer } from "./media/uploads";

function stringValues(env: object): RawEnv {
  const out: RawEnv = {};
  for (const [key, value] of Object.entries(env)) if (typeof value === "string") out[key] = value;
  return out;
}

export async function runtimeFor(url: URL): Promise<Deps> {
  const { env, ctx } = await getCloudflareContext({ async: true });
  const raw: RawEnv = { ...process.env, ...stringValues(env) };
  let devSecrets: DevSecrets | undefined;
  if (process.env.NODE_ENV !== "production") {
    const { localDevSecrets } = await import("./db/local");
    devSecrets = localDevSecrets(typeof raw.PK_DATA_DIR === "string" && raw.PK_DATA_DIR ? raw.PK_DATA_DIR : ".data");
  }
  const config = readConfig(raw, devSecrets);
  const media = (env as { MEDIA?: MediaBucket }).MEDIA;
  if (!media) throw new ConfigError("The MEDIA R2 binding is missing; check wrangler.jsonc.");
  const db = await openDb(config);
  const origin = config.siteUrl ?? url.origin;
  return {
    db,
    media,
    config,
    auth: createAuth(db, config, origin),
    signer: config.r2 ? r2Signer(config.r2) : localSigner(origin, config.mediaSecret),
    origin,
    now: () => new Date(),
    waitUntil: (work) => ctx.waitUntil(work.catch((error: unknown) => console.error("background work failed", error))),
  };
}

export function runtimeForRequest(request: Request): Promise<Deps> {
  return runtimeFor(new URL(request.url));
}

/** For server components and server actions, which have headers but no Request. */
export async function runtimeForPage(): Promise<{ deps: Deps; headers: Headers }> {
  const h = await headers();
  const host = h.get("x-forwarded-host") ?? h.get("host") ?? "localhost";
  const local = /^(localhost|127\.0\.0\.1|\[::1\])(:\d+)?$/.test(host);
  const proto = h.get("x-forwarded-proto") ?? (local ? "http" : "https");
  return { deps: await runtimeFor(new URL(`${proto}://${host}/`)), headers: new Headers(h) };
}
