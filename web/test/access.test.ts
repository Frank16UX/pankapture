import { describe, expect, it } from "vitest";
import { decideAccess, isPublicLink } from "@/lib/access";

const now = new Date("2026-12-01T12:00:00Z");
const base = { access: "link" as const, passwordHash: null, expiresAt: null };
const facts = (overrides: Partial<Parameters<typeof decideAccess>[0]> = {}) => ({
  video: base,
  isOwner: false,
  viewer: null,
  inviteValid: false,
  passwordFingerprint: null,
  now,
  ...overrides,
});

describe("access rules", () => {
  it("lets anyone with the link watch a link video", () => {
    expect(decideAccess(facts())).toMatchObject({ ok: true, asOwner: false });
    expect(isPublicLink(base, now)).toBe(true);
  });

  it("refuses expired videos, except to the owner", () => {
    const video = { ...base, expiresAt: new Date(now.getTime() - 1) };
    expect(decideAccess(facts({ video }))).toEqual({ ok: false, reason: "expired" });
    expect(decideAccess(facts({ video, isOwner: true }))).toMatchObject({ ok: true, asOwner: true });
    expect(isPublicLink(video, now)).toBe(false);
    expect(decideAccess(facts({ video: { ...base, expiresAt: new Date(now.getTime() + 1000) } }))).toMatchObject({ ok: true });
  });

  it("needs a live invite for invited-only videos", () => {
    const video = { ...base, access: "invited" as const };
    expect(decideAccess(facts({ video }))).toEqual({ ok: false, reason: "invite-required" });
    const viewer = { v: "vid", w: "w1", i: "invite-1" };
    expect(decideAccess(facts({ video, viewer, inviteValid: false }))).toEqual({ ok: false, reason: "invite-required" });
    expect(decideAccess(facts({ video, viewer, inviteValid: true }))).toMatchObject({ ok: true });
    expect(decideAccess(facts({ video, isOwner: true }))).toMatchObject({ ok: true, asOwner: true });
    expect(isPublicLink(video, now)).toBe(false);
  });

  it("needs the current password's fingerprint for password videos", () => {
    const video = { ...base, passwordHash: "pbkdf2-sha256$…" };
    expect(decideAccess(facts({ video, passwordFingerprint: "abcd" }))).toEqual({ ok: false, reason: "password-required" });
    const old = { v: "vid", w: "w1", p: "old-one" };
    expect(decideAccess(facts({ video, viewer: old, passwordFingerprint: "abcd" }))).toEqual({ ok: false, reason: "password-required" });
    const current = { v: "vid", w: "w1", p: "abcd" };
    expect(decideAccess(facts({ video, viewer: current, passwordFingerprint: "abcd" }))).toMatchObject({ ok: true });
    expect(isPublicLink(video, now)).toBe(false);
  });

  it("checks the invite before the password", () => {
    const video = { ...base, access: "invited" as const, passwordHash: "x" };
    expect(decideAccess(facts({ video, passwordFingerprint: "f" }))).toEqual({ ok: false, reason: "invite-required" });
    const viewer = { v: "vid", w: "w1", i: "inv" };
    expect(decideAccess(facts({ video, viewer, inviteValid: true, passwordFingerprint: "f" }))).toEqual({
      ok: false,
      reason: "password-required",
    });
  });
});
