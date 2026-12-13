import { defineCloudflareConfig } from "@opennextjs/cloudflare";

// Every page is rendered per request (access checks, nonces), so the site needs
// no incremental cache.
const config = {
  ...defineCloudflareConfig({}),
  // OpenNext runs this (in standalone mode) instead of the package's `build`
  // script, which is OpenNext itself.
  buildCommand: "pnpm run build:next",
};

export default config;
