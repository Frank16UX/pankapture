// pnpm db:migrate — applies the migrations in drizzle/.
// With DATABASE_URL set it migrates that Postgres (Neon, over HTTP);
// otherwise the local PGlite database in PK_DATA_DIR (default .data/).
import { neon } from "@neondatabase/serverless";
import { drizzle } from "drizzle-orm/neon-http";
import { migrate } from "drizzle-orm/neon-http/migrator";
import { fail, loadLocalEnv } from "./lib";

loadLocalEnv();

async function main() {
  const url = process.env.DATABASE_URL?.trim();
  if (url) {
    await migrate(drizzle({ client: neon(url) }), { migrationsFolder: "drizzle" });
    console.log("Migrated the database at DATABASE_URL.");
    return;
  }
  const dataDir = process.env.PK_DATA_DIR?.trim() || ".data";
  const { openLocalDb } = await import("../src/lib/db/local");
  await openLocalDb(dataDir);
  console.log(`Migrated the local database in ${dataDir}/pglite.`);
}

main().then(
  () => process.exit(0),
  (error: unknown) => fail(`Migration failed: ${error instanceof Error ? error.message : String(error)}`),
);
