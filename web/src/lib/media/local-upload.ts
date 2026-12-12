// PUT /api/local-upload?key=…&size=…&expires=…&signature=… — the local
// stand-in for presigned R2 PUTs. It exists only when no R2 credentials are
// configured (and never in production) and streams the body into MEDIA.
import type { Deps } from "../deps";
import { verifyLocalUpload } from "./uploads";

function text(status: number, message: string): Response {
  return new Response(message, { status, headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" } });
}

export function localUploadsEnabled(deps: Pick<Deps, "config">): boolean {
  return !deps.config.production && deps.config.r2 === null;
}

export async function handleLocalUpload(request: Request, deps: Deps): Promise<Response> {
  if (!localUploadsEnabled(deps)) return text(404, "Not found.");
  if (request.method !== "PUT") return new Response(null, { status: 405, headers: { Allow: "PUT" } });
  const grant = await verifyLocalUpload(new URL(request.url), deps.config.mediaSecret, deps.now());
  if (!grant) return text(403, "The upload URL is invalid or has expired.");
  const declared = request.headers.get("content-length");
  if (declared === null || Number(declared) !== grant.size) {
    return text(400, `Send exactly ${grant.size} bytes with a matching Content-Length.`);
  }
  // R2 needs a body of known length. workerd (wrangler preview) can stream
  // through a FixedLengthStream; `next dev` reaches R2 through a local proxy,
  // so there the body is read into memory first (development only).
  const Fixed = (globalThis as { FixedLengthStream?: new (length: number) => TransformStream<Uint8Array, Uint8Array> })
    .FixedLengthStream;
  const body =
    request.body && Fixed ? request.body.pipeThrough(new Fixed(grant.size)) : new Uint8Array(await request.arrayBuffer());
  const stored = await deps.media.put(grant.key, body);
  if (!stored || stored.size !== grant.size) {
    await deps.media.delete(grant.key);
    return text(400, `Expected ${grant.size} bytes.`);
  }
  return new Response(null, { status: 200, headers: { ETag: stored.httpEtag } });
}
