import { defineConfig } from "drizzle-kit";

// Generates SQL migrations into drizzle/ from the schema. The same migrations
// run on PGlite (local, tests) and on Neon (production): `pnpm db:migrate`.
export default defineConfig({
  dialect: "postgresql",
  schema: "./src/lib/db/schema.ts",
  out: "./drizzle",
  strict: true,
});
