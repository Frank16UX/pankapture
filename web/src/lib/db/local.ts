// Local development and tests: PGlite (Postgres compiled to WebAssembly),
// stored in <dataDir>/pglite or in memory. Never bundled into the Worker.
import { PGlite } from "@electric-sql/pglite";
import { drizzle } from "drizzle-orm/pglite";
import { migrate } from "drizzle-orm/pglite/migrator";
import fs from "node:fs";
import path from "node:path";
import { randomBytes, toBase64Url } from "../crypto";
import type { DevSecrets } from "../env";
import type { Db } from "./index";
import * as schema from "./schema";

export const MIGRATIONS_FOLDER = path.resolve(process.cwd(), "drizzle");

const LOCAL_DB = Symbol.for("pankapture.localDb");

type Global = typeof globalThis & { [LOCAL_DB]?: Promise<Db> };

/**
 * PGlite is single-process: two processes writing one data directory corrupt
 * it. A PID lock makes the second one fail with a clear message instead.
 */
function acquireLock(dataDir: string): void {
  const lockFile = path.join(dataDir, "pglite.lock");
  try {
    const holder = Number(fs.readFileSync(lockFile, "utf8"));
    if (holder && holder !== process.pid && isAlive(holder)) {
      throw new Error(
        `The local database in ${dataDir} is open in another process (PID ${holder}), probably \`pnpm dev\`. ` +
          "Stop it first, or point PK_DATA_DIR at another folder.",
      );
    }
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
  fs.writeFileSync(lockFile, String(process.pid));
  process.once("exit", () => {
    try {
      if (Number(fs.readFileSync(lockFile, "utf8")) === process.pid) fs.unlinkSync(lockFile);
    } catch {
      // Already gone.
    }
  });
}

function isAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
  }
}

/** Opens (once per process) the file-backed database and applies migrations. */
export function openLocalDb(dataDir: string): Promise<Db> {
  const g = globalThis as Global;
  // Shared through globalThis: Next's dev server can load this module more than once.
  g[LOCAL_DB] ??= (async () => {
    fs.mkdirSync(dataDir, { recursive: true });
    acquireLock(dataDir);
    const client = await PGlite.create(path.join(dataDir, "pglite"));
    const db = drizzle({ client, schema });
    await migrate(db, { migrationsFolder: MIGRATIONS_FOLDER });
    return db as unknown as Db;
  })();
  return g[LOCAL_DB];
}

/** A fresh in-memory database with migrations applied (tests). */
export async function openMemoryDb(): Promise<{ db: Db; close: () => Promise<void> }> {
  const client = await PGlite.create();
  const db = drizzle({ client, schema });
  await migrate(db, { migrationsFolder: MIGRATIONS_FOLDER });
  return { db: db as unknown as Db, close: () => client.close() };
}

/**
 * Development secrets, generated once into <dataDir>/dev-secrets.json so
 * sessions and links survive restarts. Production never reads this.
 */
export function localDevSecrets(dataDir: string): DevSecrets {
  const file = path.join(dataDir, "dev-secrets.json");
  try {
    const saved = JSON.parse(fs.readFileSync(file, "utf8")) as Partial<DevSecrets>;
    if (saved.authSecret && saved.mediaSecret) return { authSecret: saved.authSecret, mediaSecret: saved.mediaSecret };
  } catch {
    // Not created yet.
  }
  const secrets = { authSecret: toBase64Url(randomBytes(32)), mediaSecret: toBase64Url(randomBytes(32)) };
  fs.mkdirSync(dataDir, { recursive: true });
  fs.writeFileSync(file, JSON.stringify(secrets, null, 2), { mode: 0o600 });
  return secrets;
}
