import { initOpenNextCloudflareForDev } from "@opennextjs/cloudflare";
import type { NextConfig } from "next";

// Headers for every response. Pages also get a per-request Content Security
// Policy with a nonce from src/middleware.ts.
const securityHeaders = [
  { key: "X-Content-Type-Options", value: "nosniff" },
  { key: "Referrer-Policy", value: "same-origin" },
  { key: "X-Frame-Options", value: "DENY" },
  { key: "Permissions-Policy", value: "camera=(), microphone=(), geolocation=(), interest-cohort=()" },
  { key: "Cross-Origin-Opener-Policy", value: "same-origin" },
];

const nextConfig: NextConfig = {
  poweredByHeader: false,
  reactStrictMode: true,
  // The site is its own pnpm workspace inside the app's repository.
  outputFileTracingRoot: process.cwd(),
  turbopack: { root: process.cwd() },
  // PGlite (local development and tests only) loads a WebAssembly Postgres
  // from disk; keep it out of the server bundle.
  serverExternalPackages: ["@electric-sql/pglite"],
  async headers() {
    return [{ source: "/:path*", headers: securityHeaders }];
  },
};

export default nextConfig;

// Gives `next dev` the Cloudflare bindings from wrangler.jsonc (R2 `MEDIA`,
// emulated locally and kept in .wrangler/).
initOpenNextCloudflareForDev();
