# Pankapture sharing site

The owner-only site that hosts videos shared from the Mac app (PRD §5.17,
[SHARING.md](../docs/SHARING.md), ADR-54 and ADR-55). The app encodes HLS and
uploads it straight to R2. This site checks who may watch, serves the media
through a cookie-gated route and keeps the comments.

- **Stack:** Next.js (App Router, TypeScript) on Cloudflare Workers through
  OpenNext, Drizzle ORM on Neon Postgres, Better Auth (email and password,
  sign-up closed), and the Vidstack player with hls.js bundled.
- **No CDN scripts or fonts.** Every page has a strict nonce-based Content
  Security Policy.

Everything runs locally without any account. With no `DATABASE_URL` the site
uses PGlite (Postgres in WebAssembly) in `.data/`, `next dev` emulates the R2
binding in `.wrangler/`, and uploads go through a signed local route instead of
presigned R2 URLs.

## Run it locally

You need Node 22 or later (24 is what CI uses), pnpm 11 and, for the sample
video, ffmpeg (`/opt/homebrew/bin/ffmpeg`, or set `FFMPEG`).

```sh
cd web
pnpm install
pnpm owner:create --email you@example.test --name "Your Name"   # asks for a password, 10+ characters
pnpm dev                                                         # http://localhost:3000
```

Sign in at <http://localhost:3000/sign-in>. To get a video to watch, leave
`pnpm dev` running and, in a second terminal:

```sh
pnpm seed:sample        # asks for the owner's email and password
```

It encodes a 30-second test video the way the app lays one out (720p and 480p
fMP4 HLS, captions, chapters, transcript, preview sprites, cover, download),
uploads it through the real API and prints its watch link. Options:
`--title`, `--access link|invited`, `--download`, `--url <site>`, `--json`.
Set `PK_DEVICE_TOKEN` (or `PK_OWNER_EMAIL` and `PK_OWNER_PASSWORD`) to skip
the questions.

The local database takes one process at a time (a lock file in `.data/`), so
run `owner:create`, `owner:reset-password` and `db:migrate` while `pnpm dev`
is stopped. To start over, stop the dev server and delete `.data/` and
`.wrangler/`.

## Scripts

| Script | What it does |
| --- | --- |
| `pnpm dev` | Dev server with local bindings, PGlite and dev secrets |
| `pnpm typecheck` | `tsc --noEmit` |
| `pnpm lint` | ESLint, no warnings allowed |
| `pnpm test` | Vitest: the API, media gate, watch flows, cookies, passwords, playlists, access rules, rate limits and the API fixtures, on in-memory PGlite and an in-memory R2 |
| `pnpm smoke` | End-to-end check: starts `next dev` on a free port with its own data in `.data/smoke`, seeds the sample through the API and checks the watch page, media gate, cookies, comments, personal links and passwords, then stops the server |
| `pnpm build` | OpenNext build: `next build` (standalone), then the Worker in `.open-next/` |
| `pnpm preview` | Builds, then runs the Worker locally with Wrangler. It runs as production, so it needs `DATABASE_URL`, the R2 keys and the secrets in `.dev.vars` |
| `pnpm run deploy` | Builds and deploys the Worker. Use `pnpm run deploy`: `pnpm deploy` is a different, built-in pnpm command |
| `pnpm db:generate` | Writes a migration in `drizzle/` after a change to `src/lib/db/schema.ts` |
| `pnpm db:migrate` | Applies migrations to Neon (`DATABASE_URL`) or the local PGlite |
| `pnpm owner:create` | Creates the only account (`--email`, `--name`; password asked, or `PK_OWNER_PASSWORD`) |
| `pnpm owner:reset-password` | Sets a new password (`--email`) and signs every browser out; device tokens keep working |
| `pnpm seed:sample` | See above |

## Environment variables

Locally all of them are optional. To override something, copy
`.dev.vars.example` to `.dev.vars` (git-ignored); the scripts read it too.
Missing secrets are generated once into `.data/dev-secrets.json`. In
production every secret is set with `wrangler secret put <NAME>` and the site
refuses to start without them.

| Name | Production | Purpose |
| --- | --- | --- |
| `DATABASE_URL` | secret, required | Neon connection string. Without it (locally) the site uses PGlite |
| `BETTER_AUTH_SECRET` | secret, required | Signs the owner's sessions (32+ random characters) |
| `MEDIA_COOKIE_SECRET` | secret, required | Signs media and viewer cookies, personal links and local upload URLs; each use gets its own derived key (32+ random characters) |
| `R2_ACCOUNT_ID` | secret, required | Cloudflare account ID, for presigned upload URLs |
| `R2_ACCESS_KEY_ID` | secret, required | R2 API token's access key ID |
| `R2_SECRET_ACCESS_KEY` | secret, required | R2 API token's secret access key |
| `R2_BUCKET_NAME` | `vars` in `wrangler.jsonc` | Bucket for presigned URLs (`pankapture-media`) |
| `SITE_URL` | optional | The public address used in links; defaults to the request's origin |
| `PK_DATA_DIR` | local only | Where PGlite and dev secrets live (`.data`) |
| `PK_DEVICE_TOKEN`, `PK_OWNER_EMAIL`, `PK_OWNER_PASSWORD`, `PK_SITE_URL`, `FFMPEG` | local only | For `seed:sample` and the owner scripts |

The media itself goes through the `MEDIA` R2 binding in `wrangler.jsonc`; the
keys above are only for signing the app's upload URLs.

## Deploying (owner, once)

These steps follow SHARING.md §10. Nothing here is automated until you do them,
and until then merges to `main` don't deploy.

1. **Cloudflare:** subscribe to Workers Paid.
   - Create the R2 bucket `pankapture-media` and keep it private.
   - Create an R2 API token with Object Read & Write on that bucket only.
     Note its access key ID and secret, and your account ID.
   - The bucket needs no CORS rules: uploads come from the app, not a browser.
2. **Neon:** create a project and copy its connection string.
3. **Secrets:** generate the two signing secrets with `openssl rand -base64 32`.
   From `web/`, run `pnpm exec wrangler login` once, then
   `pnpm exec wrangler secret put <NAME>` for each of these names:
   - `DATABASE_URL`
   - `BETTER_AUTH_SECRET`
   - `MEDIA_COOKIE_SECRET`
   - `R2_ACCOUNT_ID`
   - `R2_ACCESS_KEY_ID`
   - `R2_SECRET_ACCESS_KEY`
   - `SITE_URL` (optional: the site's public address)
4. **Database and owner:** run both with the production connection string in
   the environment for that one command. Keep it in the Keychain rather than
   your shell history or `.dev.vars`; `.dev.vars` would point `pnpm dev` at
   production.
   ```sh
   security add-generic-password -a "$USER" -s pankapture-database-url -w   # paste it at the hidden prompt
   DATABASE_URL="$(security find-generic-password -s pankapture-database-url -w)" pnpm db:migrate
   DATABASE_URL="$(security find-generic-password -s pankapture-database-url -w)" pnpm owner:create --email you@example.com --name "Your Name"
   ```
5. **Deploy:** `pnpm run deploy`. The site is at
   `https://pankapture-share.<your-subdomain>.workers.dev`.
6. **In the app:** Settings ▸ Sharing, enter the address and sign in.

**Continuous deployment** (`.github/workflows/web.yml`): pull requests that
touch `web/**` run typecheck, lint, tests and the build. To deploy from `main`:

1. In the repository settings, add an environment named `web`. Under
   deployment branches and tags, allow only `main`.
2. Add these secrets to that environment:
   - `CLOUDFLARE_API_TOKEN`: a token that can edit Workers (the "Edit
     Cloudflare Workers" template).
   - `CLOUDFLARE_ACCOUNT_ID`
   - `DATABASE_URL`
3. Add the repository variable `WEB_DEPLOY_ENABLED` with the value `true`.

From then on, each merge that touches `web/**` runs the migrations and then
deploys. `release.yml` ignores `web/**`, so site changes don't publish a Mac
release.

## How it fits together

- `src/lib/api/` is the app's API (SHARING §6): `contract.ts` holds the zod
  schemas, `router.ts` the routes. `test/fixtures/api/` holds example requests
  and responses for every route. The tests check them against the schemas and
  the live router, and the app's tests can decode the same files (see that
  folder's README).
- `src/lib/media/gate.ts` is the media gate, `/m/<id>/<version>/<path>`. It
  checks the `pkm_<id>` cookie, generates the master and subtitle playlists,
  and streams everything else from R2 with byte ranges.
- `src/lib/watch.ts` covers the viewer side: access decisions, personal
  links, passwords, the media cookie and comments.
- `src/lib/versions.ts` covers uploads, completion, activation (the 1080p
  rendition first), retiring old versions and deleting their files an hour
  later, and "Drop 4K".
- `src/middleware.ts` sets the per-request nonce and the Content Security
  Policy, and moves `?k=` personal links to a route that swaps them for a
  cookie.

## Differences from SHARING.md

- **Personal-link tokens** are derived from the invite's ID with a server key
  and stored only as a SHA-256 hash. A database leak reveals no working link,
  and the owner's pages can still show any invite's link again.
- **`R2_ACCOUNT_ID`** is an extra secret, needed to sign upload URLs.
- **Rate limits** (passwords, comments, device sign-in, owner sign-in) live in
  Postgres tables (`rate_limit` and Better Auth's), because Worker instances
  share no memory.
- **Comment polls:** `serverTime` runs 10 seconds behind the clock, and a page
  holds only comments up to it. Sent back as `since`, it gives each comment
  exactly once, even one written while the poll ran.
- **Older versions:** the watch session accepts `{ "version": n }`. A page
  already playing an older version keeps it while that version's files exist
  (one hour after it's replaced), so renewing the cookie never cuts playback
  off mid-stream.
- **The deploy command** is `pnpm run deploy`, not `pnpm deploy` as written in
  §10.
- **Middleware:** it uses `src/middleware.ts`, which Next.js 16 marks as
  deprecated in favour of a Node-only `proxy.ts`. The Workers build needs the
  middleware form, and the dev server logs a deprecation warning.
- **Styles:** the CSP allows `style-src 'unsafe-inline'`, which the player and
  Next.js need. Scripts stay nonce-only.
- **Captions** reach the player only through the master playlist's subtitles
  group.
- **Comment markers** on the scrubber are drawn onto the player's time slider
  for the eye only. The Comments tab is the accessible list of them.
- **Expiry:** the owner's page sets it as never, keep, or 1, 7, 30 or 90 days
  from now. The API takes any date.
- **The player library**, Vidstack, is in security-fix-only maintenance until
  January 2028. Its successor is a new major line of a different player, so a
  migration should be planned before then.
