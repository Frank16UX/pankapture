import { eq } from "drizzle-orm";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { video } from "@/lib/db/schema";
import { RETIRED_GRACE_MS, sweepRetiredVersions } from "@/lib/versions";
import {
  handleCommentDelete,
  handleCommentsGet,
  handleCommentsPost,
  handleCover,
  handleEnter,
  handleSession,
  handleUnlock,
} from "@/lib/watch";
import { addCookies, browser, call, ORIGIN, OWNER, publishVideo, sampleFiles, signedInDevice, testEnv, type TestEnv } from "./helpers";

type Body = Record<string, any>; // eslint-disable-line @typescript-eslint/no-explicit-any

let env: TestEnv;
let token: string;
let ownerCookie: string;

beforeAll(async () => {
  env = await testEnv();
  ({ token } = await signedInDevice(env));
  const signIn = (await env.deps.auth.api.signInEmail({
    body: { email: OWNER.email, password: OWNER.password },
    asResponse: true,
  })) as Response;
  expect(signIn.status).toBe(200);
  ownerCookie = addCookies("", signIn);
});
afterAll(() => env.close());

const session = (slug: string, cookie = "", init: RequestInit = {}) =>
  handleSession(browser(`/api/watch/${slug}/session`, { method: "POST", cookie, ...init }), env.deps, slug);

const enter = (slug: string, k: string, cookie = "") => handleEnter(browser(`/v/${slug}/enter?k=${k}`, { cookie }), env.deps, slug);

const unlock = (slug: string, password: string, cookie = "", ip = "192.0.2.1") =>
  handleUnlock(
    browser(`/v/${slug}/unlock`, {
      method: "POST",
      cookie,
      headers: { "Content-Type": "application/x-www-form-urlencoded", "cf-connecting-ip": ip },
      body: new URLSearchParams({ password }).toString(),
    }),
    env.deps,
    slug,
  );

const postComment = (slug: string, body: Record<string, unknown>, cookie = "", ip = "192.0.2.1") =>
  handleCommentsPost(
    browser(`/api/watch/${slug}/comments`, {
      method: "POST",
      cookie,
      headers: { "Content-Type": "application/json", "cf-connecting-ip": ip },
      body: JSON.stringify(body),
    }),
    env.deps,
    slug,
  );

async function inviteFor(id: string, name: string) {
  const reply = await call<Body>(env, "POST", `videos/${id}/invites`, { token, body: { name } });
  return { id: reply.body.invite.id as string, k: new URL(reply.body.invite.url).searchParams.get("k")! };
}

describe("watch session", () => {
  it("gives anyone with a link video the media cookie for the active version", async () => {
    const { id, slug } = await publishVideo(env, token);
    const response = await session(slug);
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ version: 1, activeVersion: 1, base: `/m/${id}/1/`, renewInSeconds: 3600 });
    const cookies = response.headers.getSetCookie();
    const media = cookies.find((c) => c.startsWith(`pkm_${id}=`))!;
    expect(media).toContain(`Path=/m/${id}/`);
    expect(media).toContain("Max-Age=14400");
    expect(media).toContain("HttpOnly");
    expect(media).toContain("SameSite=Lax");
    expect(media).not.toContain("Secure"); // plain-HTTP localhost only
    expect(cookies.some((c) => c.startsWith(`pkv_${id}=`))).toBe(true);
  });

  it("refuses other sites, and videos still processing", async () => {
    const { slug } = await publishVideo(env, token);
    const foreign = await session(slug, "", { headers: { Origin: "https://elsewhere.example" } });
    expect(foreign.status).toBe(403);
    expect((await foreign.json()).error.code).toBe("cross_origin");

    const created = await call<Body>(env, "POST", "videos", { token, body: { title: "Soon", duration: 5, width: 1280, height: 720 } });
    const processing = await session(created.body.video.slug);
    expect(processing.status).toBe(409);
    expect((await session("nosuchslug")).status).toBe(404);
  });

  it("keeps a page on the version it is playing until that version's files are gone", async () => {
    const { id, slug } = await publishVideo(env, token);
    await publishVideo(env, token, { id, files: sampleFiles("v2") });
    const json = { "Content-Type": "application/json" };
    const keep = await session(slug, "", { headers: json, body: JSON.stringify({ version: 1 }) });
    expect(await keep.json()).toMatchObject({ version: 1, activeVersion: 2, base: `/m/${id}/1/` });
    const unknown = await session(slug, "", { headers: json, body: JSON.stringify({ version: 7 }) });
    expect((await unknown.json()).version).toBe(2);

    const saved = env.clock.now;
    env.clock.now = new Date(saved.getTime() + RETIRED_GRACE_MS + 1000);
    await sweepRetiredVersions(env.deps, 50);
    env.clock.now = saved;
    const after = await session(slug, "", { headers: json, body: JSON.stringify({ version: 1 }) });
    expect((await after.json()).version).toBe(2);
  });
});

describe("personal links", () => {
  it("lets only invited viewers watch, and drops the token from the address", async () => {
    const { id, slug } = await publishVideo(env, token, { video: { access: "invited" } });
    const refused = await session(slug);
    expect(refused.status).toBe(403);
    expect((await refused.json()).error.code).toBe("invite-required");

    const { id: inviteId, k } = await inviteFor(id, "Dana");
    const entered = await enter(slug, k);
    expect(entered.status).toBe(303);
    expect(entered.headers.get("Location")).toBe(`/v/${slug}`);
    expect(entered.headers.get("Referrer-Policy")).toBe("no-referrer");
    const cookie = addCookies("", entered);
    expect(cookie).toContain(`pkv_${id}=`);

    const allowed = await session(slug, cookie);
    expect(allowed.status).toBe(200);

    const bogus = await enter(slug, "A".repeat(22));
    expect(bogus.headers.get("Location")).toBe(`/v/${slug}?invite=invalid`);
    expect(bogus.headers.getSetCookie()).toEqual([]);

    // Another video's token opens nothing here.
    const other = await publishVideo(env, token, { video: { access: "invited" } });
    const otherInvite = await inviteFor(other.id, "Eli");
    expect((await enter(slug, otherInvite.k)).headers.get("Location")).toBe(`/v/${slug}?invite=invalid`);

    await call(env, "DELETE", `videos/${id}/invites/${inviteId}`, { token });
    expect((await session(slug, cookie)).status).toBe(403);
  });
});

describe("passwords", () => {
  it("asks for the password, checks it, and forgets it when the owner changes it", async () => {
    const { id, slug } = await publishVideo(env, token, { video: { password: "open sesame" } });
    const refused = await session(slug);
    expect((await refused.json()).error.code).toBe("password-required");

    const wrong = await unlock(slug, "open says me");
    expect(wrong.status).toBe(303);
    expect(wrong.headers.get("Location")).toBe(`/v/${slug}?error=password`);
    expect(wrong.headers.getSetCookie()).toEqual([]);

    const right = await unlock(slug, "open sesame");
    expect(right.headers.get("Location")).toBe(`/v/${slug}`);
    const cookie = addCookies("", right);
    expect((await session(slug, cookie)).status).toBe(200);

    await call(env, "PATCH", `videos/${id}`, { token, body: { password: "new password" } });
    expect((await session(slug, cookie)).status).toBe(403);
  });

  it("limits password attempts per address", async () => {
    const { slug } = await publishVideo(env, token, { video: { password: "open sesame" } });
    for (let i = 0; i < 10; i++) {
      expect((await unlock(slug, `guess ${i}`, "", "192.0.2.77")).headers.get("Location")).toBe(`/v/${slug}?error=password`);
    }
    expect((await unlock(slug, "open sesame", "", "192.0.2.77")).headers.get("Location")).toBe(`/v/${slug}?error=limit`);
    expect((await unlock(slug, "open sesame", "", "192.0.2.78")).headers.get("Location")).toBe(`/v/${slug}`);
  });

  it("ignores unlock posts from other sites", async () => {
    const { slug } = await publishVideo(env, token, { video: { password: "open sesame" } });
    const response = await handleUnlock(
      new Request(`${ORIGIN}/v/${slug}/unlock`, {
        method: "POST",
        headers: { Origin: "https://elsewhere.example", "Content-Type": "application/x-www-form-urlencoded" },
        body: "password=open+sesame",
      }),
      env.deps,
      slug,
    );
    expect(response.headers.get("Location")).toBe(`/v/${slug}`);
    expect(response.headers.getSetCookie()).toEqual([]);
  });
});

describe("expiry and the owner", () => {
  it("closes expired videos to viewers but not to the owner", async () => {
    const { id, slug } = await publishVideo(env, token, { video: { access: "invited", password: "open sesame" } });
    await env.deps.db.update(video).set({ expiresAt: new Date(env.clock.now.getTime() - 1000) }).where(eq(video.id, id));
    expect((await (await session(slug)).json()).error.code).toBe("expired");
    const owner = await session(slug, ownerCookie);
    expect(owner.status).toBe(200);
    // The owner gets no viewer cookie.
    expect(owner.headers.getSetCookie().filter((c) => c.startsWith("pkv_"))).toEqual([]);
  });
});

describe("comments", () => {
  it("needs a name, keeps text as text and remembers whose comment it is", async () => {
    const { slug } = await publishVideo(env, token);
    const nameless = await postComment(slug, { body: "Hi", time: 1 });
    expect(nameless.status).toBe(400);
    expect((await nameless.json()).error.code).toBe("name_required");

    const posted = await postComment(slug, { name: " Sam ", body: "<script>alert(1)</script>\n\n\n\nok", time: 99 });
    expect(posted.status).toBe(201);
    const { comment } = await posted.json();
    expect(comment).toMatchObject({ authorName: "Sam", body: "<script>alert(1)</script>\n\nok", time: 12, mine: true, invited: false });
    const cookie = addCookies("", posted);

    const listed = await handleCommentsGet(browser(`/api/watch/${slug}/comments`, { cookie }), env.deps, slug);
    expect((await listed.json()).comments[0]).toMatchObject({ id: comment.id, mine: true });
    const stranger = await handleCommentsGet(browser(`/api/watch/${slug}/comments`), env.deps, slug);
    expect((await stranger.json()).comments[0].mine).toBe(false);
  });

  it("limits comments to 2,000 characters", async () => {
    const { slug } = await publishVideo(env, token);
    const long = await postComment(slug, { name: "Sam", body: "x".repeat(2001), time: 0 });
    expect(long.status).toBe(400);
    expect((await long.json()).error.code).toBe("invalid_body");
    expect((await postComment(slug, { name: "Sam", body: "x".repeat(2000), time: 0 })).status).toBe(201);
  });

  it("keeps replies one level deep, at the thread's moment", async () => {
    const { slug } = await publishVideo(env, token);
    const root = (await (await postComment(slug, { name: "A", body: "Root", time: 5 })).json()).comment;
    const reply = (await (await postComment(slug, { name: "B", body: "Reply", time: 9, parentId: root.id })).json()).comment;
    const nested = (await (await postComment(slug, { name: "C", body: "Nested", time: 1, parentId: reply.id })).json()).comment;
    expect(reply).toMatchObject({ parentId: root.id, time: 5 });
    expect(nested).toMatchObject({ parentId: root.id, time: 5 });
    const gone = await postComment(slug, { name: "D", body: "?", time: 1, parentId: "00000000-0000-4000-8000-000000000000" });
    expect((await gone.json()).error.code).toBe("invalid_parent");
  });

  it("allows ten comments an hour per viewer", async () => {
    const { slug } = await publishVideo(env, token);
    const first = await postComment(slug, { name: "Sam", body: "1", time: 0 }, "", "192.0.2.10");
    const cookie = addCookies("", first);
    for (let i = 2; i <= 10; i++) {
      // A different address each time: the per-viewer limit applies on its own.
      expect((await postComment(slug, { name: "Sam", body: String(i), time: 0 }, cookie, `192.0.2.${10 + i}`)).status).toBe(201);
    }
    const limited = await postComment(slug, { name: "Sam", body: "11", time: 0 }, cookie, "192.0.2.99");
    expect(limited.status).toBe(429);
    expect(Number(limited.headers.get("Retry-After"))).toBeGreaterThan(0);
    const saved = env.clock.now;
    env.clock.now = new Date(saved.getTime() + 3600_000);
    expect((await postComment(slug, { name: "Sam", body: "later", time: 0 }, cookie, "192.0.2.99")).status).toBe(201);
    env.clock.now = saved;
  });

  it("allows ten comments an hour per address, whatever the cookie", async () => {
    const { slug } = await publishVideo(env, token);
    for (let i = 0; i < 10; i++) expect((await postComment(slug, { name: `V${i}`, body: "hi", time: 0 }, "", "192.0.2.200")).status).toBe(201);
    expect((await postComment(slug, { name: "V10", body: "hi", time: 0 }, "", "192.0.2.200")).status).toBe(429);
  });

  it("uses the invite's name for invited viewers, and the owner's name for the owner", async () => {
    const { id, slug } = await publishVideo(env, token, { video: { access: "invited" } });
    const { k } = await inviteFor(id, "Dana");
    const cookie = addCookies("", await enter(slug, k));
    const invited = (await (await postComment(slug, { name: "Someone else", body: "Hi", time: 0 }, cookie)).json()).comment;
    expect(invited).toMatchObject({ authorName: "Dana", invited: true });
    const owner = (await (await postComment(slug, { body: "Thanks", time: 0 }, ownerCookie)).json()).comment;
    expect(owner).toMatchObject({ authorName: OWNER.name, isOwner: true });
  });

  it("refuses comments when the owner turned them off", async () => {
    const { id, slug } = await publishVideo(env, token);
    await call(env, "PATCH", `videos/${id}`, { token, body: { allowComments: false } });
    expect((await (await postComment(slug, { name: "Sam", body: "Hi", time: 0 })).json()).error.code).toBe("comments_closed");
  });

  it("lets only the owner delete comments, with their replies", async () => {
    const { slug } = await publishVideo(env, token);
    const root = (await (await postComment(slug, { name: "A", body: "Root", time: 0 })).json()).comment;
    await postComment(slug, { name: "B", body: "Reply", time: 0, parentId: root.id });
    const remove = (commentId: string, cookie: string) =>
      handleCommentDelete(browser(`/api/watch/${slug}/comments/${commentId}`, { method: "DELETE", cookie }), env.deps, slug, commentId);

    expect((await remove(root.id, "")).status).toBe(403);
    expect((await remove("not-a-uuid", ownerCookie)).status).toBe(400);
    expect((await remove(root.id, ownerCookie)).status).toBe(204);
    expect((await remove(root.id, ownerCookie)).status).toBe(404);
    const listed = await handleCommentsGet(browser(`/api/watch/${slug}/comments`), env.deps, slug);
    expect((await listed.json()).comments).toEqual([]);
  });
});

describe("cover image", () => {
  it("is public for link videos and private behind a password", async () => {
    const open = await publishVideo(env, token);
    const cover = await handleCover(browser(`/v/${open.slug}/cover`), env.deps, open.slug);
    expect(cover.status).toBe(200);
    expect(cover.headers.get("Cache-Control")).toBe("public, max-age=300");
    expect(cover.headers.get("Content-Type")).toBe("image/jpeg");

    const locked = await publishVideo(env, token, { video: { password: "open sesame" } });
    expect((await handleCover(browser(`/v/${locked.slug}/cover`), env.deps, locked.slug)).status).toBe(403);
    const cookie = addCookies("", await unlock(locked.slug, "open sesame", "", "192.0.2.150"));
    const unlocked = await handleCover(browser(`/v/${locked.slug}/cover`, { cookie }), env.deps, locked.slug);
    expect(unlocked.status).toBe(200);
    expect(unlocked.headers.get("Cache-Control")).toBe("private, max-age=300");
  });
});
