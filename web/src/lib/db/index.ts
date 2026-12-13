import { neon } from "@neondatabase/serverless";
import { drizzle } from "drizzle-orm/neon-http";
import type { PgDatabase, PgQueryResultHKT } from "drizzle-orm/pg-core";
import { ConfigError, type AppConfig } from "../env";
import * as schema from "./schema";

export type Schema = typeof schema;
/** Either driver: Neon over HTTP in production, PGlite locally and in tests. */
export type Db = PgDatabase<PgQueryResultHKT, Schema>;

/**
 * Opens the database. Neon's HTTP driver holds no connection, so a client per
 * request is cheap and safe on Workers. Neither driver is used with
 * interactive transactions: Neon's HTTP driver has none.
 */
export async function openDb(config: AppConfig): Promise<Db> {
  if (config.databaseUrl) {
    return drizzle({ client: neon(config.databaseUrl), schema }) as unknown as Db;
  }
  // `next build` inlines NODE_ENV, so this branch (and PGlite) never reaches the Worker bundle.
  if (process.env.NODE_ENV !== "production") {
    const { openLocalDb } = await import("./local");
    return openLocalDb(config.dataDir);
  }
  throw new ConfigError("DATABASE_URL is not set.");
}
