// Upload URLs (SHARING.md §5). In production, presigned R2 PUTs scoped to one
// key and length for an hour. Locally, where there's no S3 endpoint, an
// HMAC-signed URL to /api/local-upload that streams into the MEDIA binding.
// The app's client treats both the same: PUT the bytes with the headers given.
import { AwsV4Signer } from "aws4fetch";
import { fromBase64Url, hmac, timingSafeEqual, toBase64Url } from "../crypto";
import type { R2Credentials } from "../env";

export const UPLOAD_URL_SECONDS = 60 * 60;

export interface SignedUrl {
  url: string;
  headers: Record<string, string>;
}

export interface UploadSigner {
  sign(key: string, size: number, expiresAt: Date): Promise<SignedUrl>;
}

function encodeKey(key: string): string {
  return key.split("/").map(encodeURIComponent).join("/");
}

export function r2Signer(r2: R2Credentials): UploadSigner {
  return {
    async sign(key, size, expiresAt) {
      const url = new URL(`https://${r2.accountId}.r2.cloudflarestorage.com/${r2.bucket}/${encodeKey(key)}`);
      const seconds = Math.max(1, Math.round((expiresAt.getTime() - Date.now()) / 1000));
      url.searchParams.set("X-Amz-Expires", String(Math.min(seconds, UPLOAD_URL_SECONDS)));
      const signer = new AwsV4Signer({
        url: url.toString(),
        method: "PUT",
        // Signing Content-Length scopes the URL to exactly this many bytes.
        headers: { "content-length": String(size) },
        accessKeyId: r2.accessKeyId,
        secretAccessKey: r2.secretAccessKey,
        service: "s3",
        region: "auto",
        signQuery: true,
        allHeaders: true,
      });
      const signed = await signer.sign();
      return { url: signed.url.toString(), headers: { "Content-Length": String(size) } };
    },
  };
}

function localPayload(key: string, size: number, expires: number): string {
  return `${key}\n${size}\n${expires}`;
}

export function localSigner(origin: string, secret: string): UploadSigner {
  return {
    async sign(key, size, expiresAt) {
      const expires = Math.floor(expiresAt.getTime() / 1000);
      const signature = toBase64Url(await hmac(secret, "local-upload", localPayload(key, size, expires)));
      const url = new URL("/api/local-upload", origin);
      url.searchParams.set("key", key);
      url.searchParams.set("size", String(size));
      url.searchParams.set("expires", String(expires));
      url.searchParams.set("signature", signature);
      return { url: url.toString(), headers: { "Content-Length": String(size) } };
    },
  };
}

export interface LocalUploadGrant {
  key: string;
  size: number;
}

/** Checks a local upload URL's signature and expiry. */
export async function verifyLocalUpload(url: URL, secret: string, now: Date): Promise<LocalUploadGrant | null> {
  const key = url.searchParams.get("key");
  const size = Number(url.searchParams.get("size"));
  const expires = Number(url.searchParams.get("expires"));
  const signature = fromBase64Url(url.searchParams.get("signature") ?? "");
  if (!key || !Number.isSafeInteger(size) || size < 0 || !Number.isSafeInteger(expires) || !signature) return null;
  if (expires * 1000 <= now.getTime()) return null;
  const expected = await hmac(secret, "local-upload", localPayload(key, size, expires));
  return timingSafeEqual(signature, expected) ? { key, size } : null;
}
