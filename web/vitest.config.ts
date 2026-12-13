import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

export default defineConfig({
  resolve: {
    // fileURLToPath, not URL.pathname: the checkout path may contain spaces.
    alias: { "@/": fileURLToPath(new URL("./src/", import.meta.url)) },
  },
  test: {
    environment: "node",
    include: ["test/**/*.test.ts"],
    // Each file starts its own in-memory PGlite; give the first start time.
    testTimeout: 30_000,
    hookTimeout: 60_000,
    pool: "forks",
  },
});
