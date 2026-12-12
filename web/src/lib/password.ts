// Per-video passwords (WEB-5): PBKDF2-SHA256 with 210,000 iterations.
import { pbkdf2Async } from "@noble/hashes/pbkdf2.js";
import { sha256 as nobleSha256 } from "@noble/hashes/sha2.js";
import { fromBase64Url, randomBytes, sha256Hex, timingSafeEqual, toBase64Url, utf8 } from "./crypto";

export const PBKDF2_ITERATIONS = 210_000;
const SALT_BYTES = 16;
const HASH_BYTES = 32;
const PREFIX = "pbkdf2-sha256";

async function derive(password: string, salt: Uint8Array<ArrayBuffer>, iterations: number): Promise<Uint8Array> {
  const secret = utf8(password.normalize("NFC"));
  try {
    const key = await crypto.subtle.importKey("raw", secret, "PBKDF2", false, ["deriveBits"]);
    const bits = await crypto.subtle.deriveBits({ name: "PBKDF2", hash: "SHA-256", salt, iterations }, key, HASH_BYTES * 8);
    return new Uint8Array(bits);
  } catch (error) {
    // Some runtimes cap WebCrypto's PBKDF2 iteration count. The same algorithm
    // in plain JavaScript gives identical output, just more slowly.
    if (error instanceof Error && error.name === "NotSupportedError") {
      return pbkdf2Async(nobleSha256, secret, salt, { c: iterations, dkLen: HASH_BYTES });
    }
    throw error;
  }
}

/** `pbkdf2-sha256$<iterations>$<salt>$<hash>`, salt and hash in base64url. */
export async function hashVideoPassword(password: string): Promise<string> {
  const salt = randomBytes(SALT_BYTES);
  const hash = await derive(password, salt, PBKDF2_ITERATIONS);
  return `${PREFIX}$${PBKDF2_ITERATIONS}$${toBase64Url(salt)}$${toBase64Url(hash)}`;
}

export async function verifyVideoPassword(password: string, stored: string): Promise<boolean> {
  const [prefix, iterationsText, saltText, hashText] = stored.split("$");
  if (prefix !== PREFIX || !iterationsText || !saltText || !hashText) return false;
  const iterations = Number(iterationsText);
  if (!Number.isInteger(iterations) || iterations < 10_000 || iterations > 2_000_000) return false;
  const salt = fromBase64Url(saltText);
  const expected = fromBase64Url(hashText);
  if (!salt || !expected) return false;
  const actual = await derive(password, salt, iterations);
  return timingSafeEqual(actual, expected);
}

/**
 * A short value that changes whenever the password does. Viewer cookies carry
 * it, so changing a video's password signs everyone out of that video.
 */
export async function passwordFingerprint(stored: string): Promise<string> {
  return (await sha256Hex(stored)).slice(0, 16);
}
