import { describe, expect, it } from "vitest";
import { hashVideoPassword, PBKDF2_ITERATIONS, passwordFingerprint, verifyVideoPassword } from "@/lib/password";

describe("video passwords", () => {
  it("hashes with PBKDF2-SHA256 at 210,000 iterations and a random salt", async () => {
    const a = await hashVideoPassword("open sesame");
    const b = await hashVideoPassword("open sesame");
    expect(PBKDF2_ITERATIONS).toBe(210_000);
    expect(a).toMatch(/^pbkdf2-sha256\$210000\$[A-Za-z0-9_-]+\$[A-Za-z0-9_-]+$/);
    expect(a).not.toBe(b);
  });

  it("verifies the right password only", async () => {
    const stored = await hashVideoPassword("open sesame");
    expect(await verifyVideoPassword("open sesame", stored)).toBe(true);
    expect(await verifyVideoPassword("open sesame ", stored)).toBe(false);
    expect(await verifyVideoPassword("", stored)).toBe(false);
  });

  it("rejects malformed or out-of-range hashes", async () => {
    expect(await verifyVideoPassword("x", "plain-text")).toBe(false);
    expect(await verifyVideoPassword("x", "pbkdf2-sha256$1$AAAA$AAAA")).toBe(false);
    expect(await verifyVideoPassword("x", "pbkdf2-sha256$99999999$AAAA$AAAA")).toBe(false);
  });

  it("fingerprints change when the password changes", async () => {
    const first = await hashVideoPassword("one password");
    const second = await hashVideoPassword("one password");
    expect(await passwordFingerprint(first)).toMatch(/^[0-9a-f]{16}$/);
    expect(await passwordFingerprint(first)).not.toBe(await passwordFingerprint(second));
  });
});
