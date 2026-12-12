# API contract fixtures

Example requests and responses for `/api/v1` (SHARING.md §6), shared by the
site and the Mac app (ADR-55). The site's tests check every file here against
the schemas in `src/lib/api/contract.ts` and against what the server really
sends (`test/fixtures.test.ts`), so a fixture can't drift from the server. The
app's tests can decode the same files to check its `Codable` types.

Files are named `<name>.request.json` and `<name>.response.json`. Routes with
no body on one side have no file for it. IDs, slugs, tokens, signatures and the
`share.example.com` origin are made up.

| Name | Method and path | Status | Request | Response | App type |
| --- | --- | --- | --- | --- | --- |
| `devices.create` | `POST /api/v1/devices` | 201 | yes | yes | `DeviceRegistration` |
| — | `DELETE /api/v1/devices/current` | 204 | — | — | — |
| `videos.create` | `POST /api/v1/videos` | 201 | yes | yes | `VideoCreateRequest` → `SharedVideo` |
| `videos.update` | `PATCH /api/v1/videos/:id` | 200 | yes | yes | `VideoPatch` → `SharedVideo` |
| — | `DELETE /api/v1/videos/:id` | 204 | — | — | — |
| `versions.create` | `POST /api/v1/videos/:id/versions` | 201 | yes | yes | `ShareManifest` → `VersionCreated` |
| `versions.uploads` | `POST /api/v1/videos/:id/versions/:v/uploads` | 200 | yes | yes | `[PresignedUpload]` |
| `versions.complete` | `POST /api/v1/videos/:id/versions/:v/complete` | 200 | yes | yes | `VersionCompletion` |
| `invites.create` | `POST /api/v1/videos/:id/invites` | 201 | yes | yes | `SharedInvite` |
| — | `DELETE /api/v1/videos/:id/invites/:invite` | 204 | — | — | — |
| `comments.video` | `GET /api/v1/videos/:id/comments?since=<ISO date>` | 200 | — | yes | `CommentPage` |
| `comments.all` | `GET /api/v1/comments?since=<ISO date>` | 200 | — | yes | `CommentPage` |
| `error.validation` | `POST /api/v1/videos` with a bad body | 400 | yes | yes | `SharingError` |
| `error.unauthorized` | any route without a device token | 401 | — | yes | `SharingError` |

Every response carries `Pankapture-Api-Version: 1`. Errors always have
`error.code` and `error.message`; `error.issues` (`[{path, message}]`) appears
on validation errors only. The issue messages come from the validator and may
change wording; clients should show them, not match on them.

Dates are ISO 8601 in UTC with milliseconds (`2026-12-01T12:00:00.000Z`).
Requests may send dates with or without fractional seconds and with any offset.

`serverTime` in a comments page runs 10 seconds behind the server's clock, and
the page holds only comments up to it. Send it back as `since` next time: each
comment then arrives exactly once, even one written while the poll ran.
