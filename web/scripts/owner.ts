// pnpm owner:create [--email you@example.com] [--name "Your Name"]
// pnpm owner:reset-password [--email you@example.com]
//
// The site has one account and no sign-up page; this creates it, or sets a new
// password (signing every browser out). The password is asked for without
// echo, or read from PK_OWNER_PASSWORD for scripted runs. Run it on a machine
// that can reach the database: DATABASE_URL for Neon, otherwise the local
// PGlite database (stop `pnpm dev` first; PGlite allows one process).
import { parseArgs } from "node:util";
import { createAuth, createOwner, MIN_OWNER_PASSWORD, resetOwnerPassword } from "../src/lib/auth";
import { randomBytes, toBase64Url } from "../src/lib/crypto";
import { openDb } from "../src/lib/db";
import { readConfig } from "../src/lib/env";
import { ask, askHidden, fail, loadLocalEnv } from "./lib";

loadLocalEnv();

const { positionals, values } = parseArgs({
  allowPositionals: true,
  options: { email: { type: "string" }, name: { type: "string" } },
});
const command = positionals[0];
if (command !== "create" && command !== "reset-password") {
  fail("Usage: tsx scripts/owner.ts create|reset-password [--email …] [--name …]");
}

async function main() {
  const dataDir = process.env.PK_DATA_DIR?.trim() || ".data";
  // Password hashing doesn't use the site's secrets, so against a remote
  // database the script needs only DATABASE_URL.
  const devSecrets = process.env.DATABASE_URL
    ? { authSecret: toBase64Url(randomBytes(32)), mediaSecret: toBase64Url(randomBytes(32)) }
    : (await import("../src/lib/db/local")).localDevSecrets(dataDir);
  const config = readConfig(process.env, devSecrets, false);
  const db = await openDb(config);
  const auth = createAuth(db, config, config.siteUrl ?? "http://localhost:3000");

  const email = values.email ?? (await ask("Email: "));
  if (!/^[^@\s]+@[^@\s]+$/.test(email)) fail("That doesn't look like an email address.");
  let password = process.env.PK_OWNER_PASSWORD ?? "";
  if (!password) {
    password = await askHidden(`Password (at least ${MIN_OWNER_PASSWORD} characters): `);
    const again = await askHidden("Again: ");
    if (password !== again) fail("The passwords don't match.");
  }

  if (command === "create") {
    const name = values.name ?? ((await ask("Name shown on your comments [Owner]: ")) || "Owner");
    const owner = await createOwner(auth, db, { email, password, name });
    console.log(`Created the owner account for ${owner.email}.`);
  } else {
    await resetOwnerPassword(auth, db, { email, password });
    console.log(`Set a new password for ${email}. Every browser was signed out; device tokens still work.`);
  }
}

main().then(
  () => process.exit(0),
  (error: unknown) => fail(error instanceof Error ? error.message : String(error)),
);
