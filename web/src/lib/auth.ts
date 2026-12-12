// Owner sign-in (WEB-1): Better Auth, email and password, sign-up closed. The
// owner account is created on the server with `pnpm owner:create`.
import { betterAuth } from "better-auth";
import { drizzleAdapter } from "better-auth/adapters/drizzle";
import { eq } from "drizzle-orm";
import type { Db } from "./db";
import { account, authRateLimit, session, user, verification } from "./db/schema";
import type { AppConfig } from "./env";

export const MIN_OWNER_PASSWORD = 10;

export function createAuth(db: Db, config: AppConfig, baseURL: string) {
  return betterAuth({
    appName: "Pankapture",
    baseURL,
    secret: config.authSecret,
    database: drizzleAdapter(db, {
      provider: "pg",
      schema: { user, session, account, verification, rateLimit: authRateLimit },
      // Neon's HTTP driver has no interactive transactions.
      transaction: false,
    }),
    emailAndPassword: {
      enabled: true,
      disableSignUp: true,
      minPasswordLength: MIN_OWNER_PASSWORD,
    },
    session: {
      expiresIn: 60 * 60 * 24 * 30,
      updateAge: 60 * 60 * 24,
    },
    rateLimit: {
      enabled: true,
      storage: "database",
      modelName: "rateLimit",
      window: 60,
      max: 100,
      customRules: { "/sign-in/email": { window: 60, max: 5 } },
    },
    advanced: {
      ipAddress: { ipAddressHeaders: ["cf-connecting-ip", "x-forwarded-for"] },
    },
    telemetry: { enabled: false },
  });
}

export type Auth = ReturnType<typeof createAuth>;

export interface Owner {
  id: string;
  name: string;
  email: string;
}

/** The signed-in owner for these request headers, or null. */
export async function ownerFromHeaders(auth: Auth, headers: Headers): Promise<Owner | null> {
  const result = await auth.api.getSession({ headers });
  if (!result) return null;
  return { id: result.user.id, name: result.user.name, email: result.user.email };
}

/** Checks the owner's email and password without starting a session (device sign-in). */
export async function verifyOwnerCredentials(auth: Auth, db: Db, email: string, password: string): Promise<Owner | null> {
  const ctx = await auth.$context;
  const [row] = await db
    .select({ id: user.id, name: user.name, email: user.email, hash: account.password })
    .from(user)
    .innerJoin(account, eq(account.userId, user.id))
    .where(eq(user.email, email.trim().toLowerCase()));
  if (!row?.hash) {
    // Spend comparable time so a missing account looks like a wrong password.
    await ctx.password.hash(password);
    return null;
  }
  const ok = await ctx.password.verify({ hash: row.hash, password });
  return ok ? { id: row.id, name: row.name, email: row.email } : null;
}

/** Creates the only account. Refuses if an owner exists already. */
export async function createOwner(auth: Auth, db: Db, input: { email: string; password: string; name: string }): Promise<Owner> {
  const existing = await db.select({ id: user.id }).from(user).limit(1);
  if (existing.length > 0) throw new Error("An owner account exists already. Use `pnpm owner:reset-password` to change its password.");
  const ctx = await auth.$context;
  if (input.password.length < MIN_OWNER_PASSWORD) throw new Error(`The password needs at least ${MIN_OWNER_PASSWORD} characters.`);
  const hash = await ctx.password.hash(input.password);
  const created = await ctx.internalAdapter.createUser(
    { email: input.email.trim().toLowerCase(), name: input.name.trim() || "Owner", emailVerified: true },
    { method: "email-password" },
  );
  await ctx.internalAdapter.linkAccount({ userId: created.id, providerId: "credential", accountId: created.id, password: hash });
  return { id: created.id, name: created.name, email: created.email };
}

/** Sets a new password and signs every browser out. Device tokens stay valid. */
export async function resetOwnerPassword(auth: Auth, db: Db, input: { email: string; password: string }): Promise<void> {
  const ctx = await auth.$context;
  if (input.password.length < MIN_OWNER_PASSWORD) throw new Error(`The password needs at least ${MIN_OWNER_PASSWORD} characters.`);
  const [owner] = await db.select({ id: user.id }).from(user).where(eq(user.email, input.email.trim().toLowerCase()));
  if (!owner) throw new Error(`No owner account with the email ${input.email}.`);
  const hash = await ctx.password.hash(input.password);
  await ctx.internalAdapter.updatePassword(owner.id, hash);
  await ctx.internalAdapter.deleteUserSessions(owner.id);
}
