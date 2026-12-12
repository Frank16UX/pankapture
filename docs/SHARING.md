# Sharing: technical design

| | |
|---|---|
| **Status** | App side built 2026-12-11 (M12); the site runs locally. Deploying it (Cloudflare and Neon accounts), the encode benchmark (§9) and QA remain. Requirements in [PRD §5.16–5.17](PRD.md#516-chapters-and-sharing-in-the-app), decisions ADR-53–ADR-55 in [ARCHITECTURE](ARCHITECTURE.md), plan in [ROADMAP M12](ROADMAP.md#m12--chapters-and-sharing) |
| **Branch** | `feat/m12-sharing` |
| **Scope** | Owner-only video sharing: the Mac prepares and uploads; a small site on the owner's Cloudflare account serves an adaptive player with chapters, captions and comments |

The PRD says *what*; this document says *how*. Prices and limits were checked in December 2026 and change; re-check them before building.

---

## 1. Summary

- **The Mac does all the media work.** After the person edits and picks Export ▸ Publish to Site, the app renders the edited video once and encodes it into HLS versions (2160p down to 480p, H.264, hardware), plus captions, chapters, scrub previews, a cover and a 1080p MP4 for downloads. The site never transcodes and never calls an AI provider.
- **Storage is Cloudflare R2,** which charges for storage only, never for viewers' traffic. The site is a Cloudflare Worker that checks who may watch and streams the files from the private bucket.
- **Accounts:** only the owner signs in (Better Auth, sign-up closed) against Neon Postgres. Viewers never need accounts: a link, a personal invite link, or a password.
- **Cost:** about **$5.50 a month at first and $15 a month after a year** of typical use; about $41 a month after a year of heavy use (§3).
- **Fast first link:** 1080p uploads first, so the link plays within minutes; the other versions follow.

## 2. Architecture

```
Mac (Pankapture)                                   Cloudflare (owner's account)                Neon
────────────────                                   ────────────────────────────                ────
Editor ─▶ one render pass ─▶ VideoToolbox ×N ─┐    Worker (site)                                Postgres
          (composition)       (one per version)│     • /            videos page (owner)  ◀────▶ owner, devices,
                                               │     • /v/<slug>    watch page                  videos, versions,
  captions.vtt, chapters, cover, previews ─────┤     • /m/<id>/…    media gate (cookie) ──┐      invites, comments
                                               │     • /api/v1/…    app API (device token)│
  Upload queue ── presigned PUT ───────────────┴──▶ R2 bucket (private) ◀─────────────────┘
       ▲                                              videos/<id>/<version>/…
       └── API: create video, presign, complete ──▶ Worker
```

## 3. Stack and cost

| Part | Choice | Why |
|---|---|---|
| Video encoding | On the Mac: VideoToolbox H.264 into fMP4 (CMAF) HLS segments | Free; keeps 4K and small text sharp with a ladder tuned for screen content; uploads less than the source would weigh |
| Storage | Cloudflare R2, one private bucket | Storage only ($0.015/GB-month, $0.0185 from 2027; 10 GB free); no fee for viewers' traffic |
| Site and API | Cloudflare Workers (Paid, $5/month), Next.js through OpenNext; React Router on Workers as the fallback | Native R2 binding; streams media with no egress fee; the free plan's 10 ms CPU is too little for password hashing |
| Database | Neon Postgres, free plan, serverless driver over HTTP | 1 GB and 100 compute-hours a month free; scales to zero (the first request after 5 idle minutes is slower) |
| Auth | Better Auth library, email and password, `disableSignUp: true`; the owner is created on the server | Sign-up off still allows creating the owner from a setup command |
| Player | Vidstack (hls.js where the browser lacks native HLS) | Auto plus each quality, captions, chapters, thumbnails, speed control |
| Email | None for now (PRD WEB-12) | Sending needs a domain the owner controls; invites are personal links |

**Monthly cost** (typical: 320 minutes uploaded and 1,500 watched a month; heavy: 1,200 uploaded and 8,000 watched; nothing deleted):

| | Typical, month 1 | Typical, month 12 | Heavy, month 12 |
|---|---|---|---|
| Workers Paid | $5 | $5 | $5 |
| R2 storage (whole ladder kept) | ~$0.50 | ~$9.50 | ~$36 |
| Neon, R2 operations | $0 | $0 | $0 |
| **Total** | **~$5.50** | **~$14.50** | **~$41** |

Dropping the 4K version of older videos (WEB-2) roughly halves storage.

**Alternatives considered:**
- **A managed video service (Mux):** less code and probably free in year one. But the Mac would upload the whole source (about 6 GB for 20 min of 4K60), the free encoding tier is unproven on small screen text, and 4K storage grows past the R2 total.
- **A cheaper managed service (Bunny Stream):** about $27 a month by month 12 at heavy use. But encoding above 1080p may cost extra, and the source is uploaded too.
- **Cloudflare Stream:** tops out at 1080p.
- **A self-hosted media server:** needs a machine.
- **Vercel's free plan:** non-commercial use only.
- **Supabase:** its free storage caps files at 50 MB.

## 4. Encoding on the Mac

**One render pass, several encoders.** The edited composition is rendered once at the top version's size (the export path, ADR-54). Each frame is scaled with Core Image to every version's size and handed to one `VTCompressionSession` per version.

**Keyframes:** a keyframe is forced (`kVTEncodeFrameOptionKey_ForceKeyFrame`) at every 6 s boundary, so all versions switch cleanly. The compressed samples go to an `AVAssetWriter` per version in passthrough, with `outputFileTypeProfile = .mpeg4AppleHLS` and `preferredOutputSegmentInterval` = 6 s. Its delegate hands over the init segment and each media segment, which are written to `Uploads/<video>/<version>/<rendition>/` and queued for upload at once.

**Playlists:** the app writes each version's media playlist (`#EXT-X-MAP`, one `#EXTINF` per segment). The Worker generates the master playlist from the versions marked ready, so a version appears only once all its files are uploaded.

**Versions:** a version is made only if it isn't bigger than the recording. Sizes follow the recording's aspect ratio, named by the shorter side. Bitrates start from the bits-per-pixel approach of ADR-30 and get tuned on real recordings (§9):

| Version | Frame rate | Average bitrate to start from | Notes |
|---|---|---|---|
| 2160p | source, ≤ 60 | 11 Mbps at 30 fps, 15 Mbps at 60 fps | Optional per video (Settings ▸ Sharing: "Highest version") |
| 1440p | source, ≤ 60 | 5 / 6.6 Mbps | |
| 1080p | source, ≤ 60 | 2.8 / 3.7 Mbps | Uploaded first; also the download MP4 |
| 720p | 30 | 1.25 Mbps | |
| 480p | 30 | 0.55 Mbps | |

All versions use H.264 High, a peak bitrate of twice the average, and 96 kbps AAC audio muxed in. Comparable open-source ladders cap at about 14 / 8 / 4.5 / 2.5 Mbps for the top four, so these starting points sit lower, as suits mostly-still screen content.

**Alongside the versions:**
- **Captions:** WebVTT from the corrected transcript (CAP-1, CAP-2), one file per language. The master playlist also lists them as a subtitles group (a one-segment WebVTT playlist), so they show in iPhone fullscreen.
- **Chapters:** WebVTT chapters and JSON (title, description, start) in edited seconds (ADR-53).
- **Transcript:** JSON sentences with times, for the Transcript tab.
- **Scrub previews:** JPEG sprite sheets with one 160 px frame every 5 s, plus a WebVTT thumbnails file.
- **Cover:** a 1920 × 1080 JPEG (CH-4).
- **Download:** the 1080p MP4 from the existing "Optimize for Sharing" export (VE-15), uploaded only if downloads are allowed.

**Time and disk:**
- **Time:** encoding every version of a 4K60 recording pushes about 880 megapixels a second through the encoder, against roughly 500 for one 4K60 stream. On an M1, expect one to two times the recording's length; an M4 Pro should be well under it. This is to measure before M12 (§9).
- **Disk:** the queue needs about the ladder's size free. Files are deleted once their upload is confirmed.

**As built:**
- **Scaling:** a `VTPixelTransferSession` per version scales each composited frame into its encoder's pixel buffer pool, not Core Image.
- **Segmenting:** with a numeric `preferredOutputSegmentInterval`, `AVAssetWriter` refuses passthrough video in HLS mode (error -11875). The writer's interval is `.indefinite` instead. The encoder calls `flushSegment()` once video and sound have both reached the next 6 s boundary, so each segment starts on the forced keyframe.
- **Sound:** the composition's mix is encoded to AAC once, to a temporary file, and passed through to every version's writer.
- **Files:** the package is written to `Uploads/<video>/package/`, with one folder per version (`1080p/init.mp4`, `1080p/00000.m4s` and so on, plus `index.m3u8`). The rest sits beside them: `previews/`, `captions/<lang>.vtt` (only when captions aren't burned into the video), `chapters.vtt`, `chapters.json`, `transcript.json`, `cover.jpg` and `download.mp4`.
- **Peaks:** each version's `BANDWIDTH` is its largest segment's bitrate, and `AVERAGE-BANDWIDTH` its mean, both measured from the files. The encoder caps each second at twice the average.

## 5. Upload

1. **Create:** the app calls `POST /api/v1/videos` with the title, summary, duration, size and access settings. It gets back the video's ID, its slug and the link, and copies the link (SH-3).
2. **Open a version:** `POST /api/v1/videos/:id/versions` sends the manifest: versions, files, sizes and SHA-256 hashes. The answer carries presigned PUT URLs (valid 1 hour, each scoped to its exact key and length), in batches of 200. Expired URLs are requested again.
3. **Upload in order:** cover, captions, chapters and transcript first; then 1080p segment by segment as they're encoded; then the other versions from the top down; then previews and the download MP4. Up to 4 parallel PUTs, with retries and exponential backoff. The manifest in `Uploads/<video>/state.json` records what's done, so the queue resumes after a dropped connection or a relaunch.
4. **Complete:** `POST /api/v1/videos/:id/versions/:v/complete` with the uploaded paths. The server checks each object's size in R2. A version becomes ready when all its files are in. The video version becomes **active** when its 1080p version (or its largest version at or below 1080p) is ready.
5. **Update in place (SH-5):** sharing again makes version `v+1` under a new prefix. Viewers switch to it when it becomes active; the old prefix is deleted an hour later. Comments keep their times and the version they were written on.

**As built:** the link is created and copied before encoding starts. Uploads start once the whole package is encoded, though, not segment by segment, because the manifest needs every file's SHA-256. The order is then metadata, the primary version, the other versions from the top down, previews, and the download. Each finished group is confirmed with `complete`, and files the server rejects go up again. `state.json` is saved every 25 files. On launch, `ShareCenter.resumeUploads()` restarts the queue and first confirms files that were sent but not yet reported. Share records live in `shares.json` (ARCHITECTURE ADR-54).

## 6. API (owner's app, `Authorization: Bearer <device token>`)

| Method and path | Body or query | Answer |
|---|---|---|
| `POST /api/v1/devices` | email, password, device name | device token (shown once) |
| `DELETE /api/v1/devices/current` | | revokes the token |
| `POST /api/v1/videos` | title, summary, duration, width, height, access | id, slug, url |
| `PATCH /api/v1/videos/:id` | title, summary, chapters, access, password, expiry, download, comments | the video |
| `DELETE /api/v1/videos/:id` | | deletes the rows and the R2 prefix |
| `POST /api/v1/videos/:id/versions` | manifest | version number, presigned uploads |
| `POST /api/v1/videos/:id/versions/:v/uploads` | paths | more presigned uploads |
| `POST /api/v1/videos/:id/versions/:v/complete` | uploaded paths | ready versions, active or not |
| `POST /api/v1/videos/:id/invites` | name, note | personal link |
| `DELETE /api/v1/videos/:id/invites/:invite` | | revokes that link |
| `GET /api/v1/videos/:id/comments` | `since` | comments |
| `GET /api/v1/comments` | `since` | new comments on every video (SH-7) |

The contract is versioned (`/api/v1`). JSON fixtures in `web/test/fixtures/api/` are checked by both the site's tests and the Swift `Sharing` tests (ADR-55).

## 7. Access and playback

**Watch page** (`/v/<slug>`; slugs are 10 random characters, so videos can't be guessed):
1. The Worker loads the video. An expired link says so.
2. **Anyone with the link:** go on to step 3.
   **Invited people only:** a personal link `/v/<slug>?k=<token>` (128-bit, stored hashed) sets a browser-session viewer cookie for that invitee (WEB-5) and redirects to the clean address. Without one, the page explains that the video is invite-only.
   **Password:** a form, checked against a PBKDF2-SHA256 hash (WebCrypto, 210,000 iterations), rate-limited per address; a correct password sets the same session cookie.
3. **Media cookie:** the page sets `pkm_<id>`, an HMAC over the video ID, version, expiry and viewer ID, with `Path=/m/<id>/`, `HttpOnly`, `Secure`, `SameSite=Lax`, valid 4 hours and renewed while the page is open.

**Media gate:** `/m/<id>/<version>/<path>` checks the cookie and streams `env.MEDIA.get(key, { range })` with the right content type (`application/vnd.apple.mpegurl`, `video/mp4`, `text/vtt`, `image/jpeg`) and `Cache-Control: private`. The master playlist is generated here from the ready versions (bandwidth, resolution, codecs, frame rate, subtitles group).

**Player** (WEB-4):
- Vidstack with Auto plus each version, 1.2× by default, ±5 s skips, and the keyboard map from the PRD.
- Chapters come from the VTT file and draw as segments on the scrubber; previews come from the thumbnails VTT.
- Safari plays HLS natively; other browsers use hls.js through Vidstack.
- Every control has an accessible name.

**The rest of the page:**
- **Comments (WEB-6):**
  - stored as plain text, up to 2,000 characters, with the version and time; replies go one level deep;
  - posted under a name (an invited viewer's name is prefilled);
  - limited to 10 an hour per viewer cookie and address;
  - the owner can delete any.
- **Link previews (WEB-8):** Open Graph tags with the cover, only for videos anyone with the link can watch.
- **Owner pages:** behind a Better Auth session. Sign-up is closed; `pnpm owner:create` and `pnpm owner:reset-password` run on the server.

## 8. Data model (Postgres)

| Table | Columns |
|---|---|
| Better Auth's tables | `user`, `session`, `account`, `verification` |
| `device` | id, user, name, token hash, created, last used, revoked |
| `video` | id, slug, owner, title, summary, duration, width, height, access (`link`, `invited`), password hash, expires, allow download, allow comments, active version, created, updated |
| `version` | id, video, number, status (`uploading`, `ready`, `retired`), chapters (JSON), captions (JSON list), created |
| `rendition` | version, name, width, height, frame rate, bandwidth, average bandwidth, codecs, segments, ready |
| `upload_file` | version, path, size, SHA-256, uploaded |
| `invite` | id, video, name, note, token hash, created, revoked |
| `comment` | id, video, version, parent, author name, invite, is owner, time, body, created, deleted |

R2 layout: `videos/<videoId>/<version>/{1080p/init.mp4, 1080p/00001.m4s, 1080p/index.m3u8, …, captions/en.vtt, chapters.vtt, transcript.json, previews/…, cover.jpg, download.mp4}`.

## 9. Measure before building

1. **Encode time:** a 10 min and a 20 min recording at 1080p60 and at 4K60, encoded into every version on the owner's Mac (M4 Pro, 24 GB). Expect it to beat the recording's length there; if it doesn't at 4K60, the default highest version becomes 1440p and 4K is opt-in. Slower Macs down to the supported floor (PRD §6.1: M1, 8 GB) are checked only if one is at hand.
2. **Bitrates:** three real recordings (a code walkthrough, a design review with small text, one with a full-frame camera), compared side by side with the source at each version; adjust the starting points so 1080p text stays crisp.
3. **Keyframe alignment:** check that every version's segments start on the same frames and that switching versions mid-playback shows no jump (Safari and Chrome).
4. **Worker streaming:** time to first frame and seeking from the media gate, on a 25 Mbps connection.

## 10. Deployment and operations

**Owner setup (once):**
1. **Cloudflare:** subscribe to Workers Paid. Create the R2 bucket `pankapture-media` (private) and an R2 API token with read and write access to that bucket only.
2. **Neon:** create a project and copy its connection string.
3. **Secrets:** `cd web && pnpm install`, then `wrangler secret put` for each of `DATABASE_URL`, `BETTER_AUTH_SECRET`, `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` and `MEDIA_COOKIE_SECRET`.
4. **Database and owner:** `pnpm db:migrate`, then `pnpm owner:create`.
5. **Deploy:** `pnpm run deploy` (plain `pnpm deploy` is pnpm's own command). The site is at `https://<worker>.<account>.workers.dev`.
6. **In the app:** Settings ▸ Sharing, enter the address, and sign in.

**Continuous deployment:**
- `web.yml` deploys from `main` with a Cloudflare API token kept in a `web` environment limited to `main`.
- Migrations run before the deploy.
- The deploy job runs only when the repository variable `WEB_DEPLOY_ENABLED` is `true`, so merges before the accounts exist neither deploy nor fail. Pull requests that touch `web/**` get install, typecheck, lint, test and build.

**As built (site, M12):** `web/README.md` lists every difference from this document. The main ones:
- **Personal links:** each token is derived from the invite's ID with a server key and stored only as a hash.
- **Rate limits** (passwords, comments, device and owner sign-in) live in Postgres, because Worker instances share no memory.
- **Comment polls:** `serverTime` runs 10 seconds behind the clock, and a page holds only comments up to it, so each comment arrives exactly once.
- **Older versions:** the watch session accepts a version, so a page already playing an older version keeps it until that version's files are deleted.
- **Styles:** the CSP allows inline styles, which the player needs; scripts stay nonce-only.
- **Player library:** Vidstack gets security fixes only until January 2028, so a move to another player is due before then.
- **Contract:** the fixtures in `web/test/fixtures/api/` are checked against the server by the site's tests and against `SharingClient` by the app's `ContractFixtureTests`.

**Operations:**
- **Backups:** Neon's restore window covers the database. R2 holds only what the Mac can upload again.
- **Deleting:** deleting a video removes its rows and its R2 prefix. "Drop 4K" removes that version's files and rows.

## 11. Security

- **No public media:** the bucket is private; files go out only through the media gate with a valid cookie. A leaked cookie works for at most 4 hours, for one video.
- **Tokens:** device tokens, invite tokens and per-video passwords are stored only as hashes. Device and invite tokens can be revoked.
- **Uploads:** presigned PUTs are scoped to one key and length for one hour. Versions are immutable once complete.
- **Pages:** a strict Content Security Policy (our own scripts only, no third parties). Comments are rendered as text. Password attempts and comments are rate-limited.
- **Secrets:** they live only in Cloudflare and in GitHub environment secrets; the repository is public (ADR-29).
- **Known trade-off:** a personal invite link can be forwarded, because there's no email check (WEB-12 adds one). Revoke the invite if that happens.

## 12. Risks and fallbacks

| Risk | Fallback |
|---|---|
| Building the HLS ladder on the Mac is real work (playlists, aligned keyframes, segment callbacks) | Ship 1080p and 720p first; add the higher versions once the pipeline is proven |
| Encoding is slower than the recording's length on a slower Mac | Highest version 1440p by default; 4K opt-in |
| OpenNext rough edges on Workers | React Router (or Hono with server-rendered pages) on Workers; the API and the data model don't change |
| R2 storage grows month after month, and its price rises in 2027 | Drop 4K from older videos; optional auto-drop after N days later |
| Neon scale-to-zero makes the first view slower | Acceptable for a few hundred views a month; Neon's paid plan keeps it warm if it isn't |

## 13. Open questions

- Default highest version: 4K or 1440p? Decide after §9.1.
- Email (WEB-12) if a domain is bought: email codes for invitees, comment alerts, password reset.
