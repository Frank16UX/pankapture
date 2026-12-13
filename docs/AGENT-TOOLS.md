# Agent tools: technical design

| | |
|---|---|
| **Status** | Built 2026-12-11 (M11); its QA with Claude Code on a real recording remains. `share`, `update_share` and `get_comments` built with sharing (M12, 2026-12-11); their QA against a live site remains. Requirements in [PRD §5.15](PRD.md#515-agent-tools), decision ADR-52 in [ARCHITECTURE](ARCHITECTURE.md), plan in [ROADMAP M11](ROADMAP.md#m11--agent-tools) |
| **Branch** | `feat/m11-agent-tools` |
| **Scope** | A local MCP server that lets coding agents (Claude Code first) read and edit recordings with Pankapture's own tools, live in the editor |

The PRD says *what*; this document says *how*: the moving parts, the conventions every tool follows, and the tool catalog.

---

## 1. Summary

- `pankapture-mcp` ships inside the app (`Contents/Helpers/`). An MCP client starts it over stdio; it forwards each call to the running app over a local socket and relays the answer.
- The app does the work in the recording's editor. Each call is one undo step, so the person can watch the edit happen and take back any of it with ⌘Z.
- Tools cover what the editor can do: reading (transcript, frames, activity), editing (cuts, zooms, camera, media, captions, chapters), saving and exporting. Sharing asks the person first.
- Nothing listens on the network. Agent tools are off until turned on in Settings ▸ Agents.

## 2. How it fits together

```
Claude Code ──stdio (MCP, JSON-RPC 2.0)──▶ pankapture-mcp ──Unix socket──▶ Pankapture.app
                                            (Contents/Helpers)               AgentBridge (app target)
                                            • MCP handshake, tool list        • runs calls on the main actor
                                            • schema checks                   • VideoEditorModel.edit(…) = 1 undo step
                                            • opens the app if needed         • Library for finding recordings
                                            • progress relay                  • confirmation sheets for sharing
```

- **Helper:** a small executable built from the `AgentTools` module (wire types, tool definitions, input schemas). It holds no state about recordings; the app is the only writer, so the open editor and the agent never fight over a project file.
- **Socket:** `~/Library/Application Support/Pankapture/Agent/agent.sock`, in a folder with mode 0700. The app accepts a connection only from a peer with the same user ID (`getpeereid`). Messages are length-prefixed JSON.
- **App not running:** the helper runs `open -g -b com.franklinperez.Pankapture` (in the background, without taking focus) and waits up to 10 s for the socket.
- **Agent tools off:** the app answers every call with `not_enabled` and the message tells the person where to turn them on.

## 3. Setup

- **Turn on:** Settings ▸ Agents ▸ **Let agents edit recordings**.
- **Claude Code:** the same pane's **Add to Claude Code** runs:
  ```
  claude mcp add --scope user --transport stdio pankapture -- "/Applications/Pankapture.app/Contents/Helpers/pankapture-mcp"
  ```
  The path is the running app's own (a development build shows its build path). The pane checks `claude mcp get pankapture` to show whether it's already added.
- **Other MCP clients:** the same pane shows the JSON to paste (`command` = the helper's path, no arguments).
- **Plugin:** `agents/claude-code/` in this repo is a Claude Code plugin with the MCP configuration and a `pankapture-editing` skill: recipes (tighten a walkthrough, zoom pass, camera and b-roll, captions, prepare to share), and habits (look at frames before zooming, summarize what changed, never share without asking). `agents/` is its marketplace:
  ```
  claude plugin marketplace add "<repo>/agents"
  claude plugin install pankapture@pankapture
  ```
  The plugin's `.mcp.json` points at `/Applications/Pankapture.app`; with the plugin installed, skip **Add to Claude Code**, or the server is listed twice.

## 4. Conventions

| Topic | Rule |
|---|---|
| **Recording IDs** | The library's capture ID (UUID string), which `list_recordings` finds. A video's absolute path also works, for recordings outside the history or when history is off. |
| **Time** | Seconds, as decimals, on the **edited** timeline: what the editor's playhead and the exported video show. The bridge converts to the project's source seconds in one place (ADR-52). Responses that change the timeline return the new edited duration. |
| **Ranges** | `{ "start": 12.4, "end": 18.0 }`, start inclusive, end exclusive, edited seconds. |
| **Positions** | Normalized to the recorded frame, `0…1`, origin at the **top left**, as in the activity log and zooms. The camera's position is its center on the recorded frame; its size is a part of the frame's shorter side. |
| **IDs of things** | Zooms, cuts, layouts, clips, chapters, suggestions and transcript words have stable IDs; tools that change one take its ID. |
| **Results** | A one-line human summary as text, plus structured JSON (`structuredContent`, with an output schema) for the agent. |
| **Undo** | Each editing call is one undo step named "Agent: <action>". `undo` and `redo` step through the editor's history, the person's edits included. |
| **Editor** | A call for a recording whose editor isn't open opens it without taking focus. While an agent is working, the editor shows an indicator with **Stop**; after Stop, calls for that editor fail with `stopped` until the person resumes. |
| **Long work** | Transcription, auto-edit, export and sharing send MCP progress notifications when the call carries a progress token. |
| **Errors** | MCP tool errors (`isError: true`) with a code and a plain sentence: `not_found`, `invalid_argument` (names the field), `out_of_range`, `unsupported` (for example smart editing on macOS 15), `busy` (an export is running), `stopped`, `declined` (the person said no), `not_enabled`, `app_unavailable`. Every input is checked before anything changes. |

## 5. Tool catalog

### Find and read

| Tool | Input | Returns |
|---|---|---|
| `list_recordings` | `query?` (name or transcript text), `since?`, `tag?`, `folder?`, `limit?` (20) | ID, name, date, duration, size, camera, transcript, shared link, editor open |
| `get_recording` | `id` | Source and edited durations, size and frame rate, tracks (system, microphone, camera), summary of edits (counts per kind), chapters, title, link |
| `get_project` | `id` | The full edit state in edited seconds: trim, cuts, splits, speed, zooms, camera and layouts, background, audio, auto-edit suggestions, captions, media and clips, chapters, metadata |
| `get_transcript` | `id`, `format` (`words`, `sentences`, `srt`), `include_removed?` | Words or sentences with IDs and times; removed words flagged. Transcribes first if needed (progress; macOS 26+) |
| `search_transcript` | `id`, `text` (at most 50 words) | Matches with times and word IDs |
| `get_activity` | `id`, `range?`, `pointer_hz?` (0 = none, up to 30) | Clicks with context, typing bursts, scrolls, drags, app switches, and optionally the pointer path (REC-16) |
| `get_frame` | `id`, `time`, `layer` (`output`, `screen`, `camera`), `width?` (≤ 1280) | A PNG image |
| `get_contact_sheet` | `id`, `range?`, `count?` (12), `width?` | One PNG grid of frames with their times |
| `open_editor` | `id`, `focus?` (false) | Opens or brings forward the recording's editor |

### Edit the timeline

| Tool | Input | Notes |
|---|---|---|
| `trim` | `start?`, `end?` | |
| `cut` | `ranges` or `word_ranges` (`[{ from_word, to_word }]`) | Joins get clean audio (AE-9) |
| `restore` | `range` | Brings back cut footage inside the range |
| `split` | `time` | |
| `set_speed` | `range`, `rate` (0.25–8) | |
| `undo` / `redo` | `steps?` (1) | |
| `save` | | Saves the project (VE-12) |

### Zoom and camera

| Tool | Input | Notes |
|---|---|---|
| `auto_zoom` | `sensitivity?` (`fewer`, `balanced`, `more`), `replace?` (true) | Replaces only automatic, unadjusted zooms (ZM-5) |
| `add_zoom` | `range`, `mode` (`auto`, `manual`), `scale?` (2), `center?`, `instant?` | `center` is required for `manual` |
| `update_zoom` | `zoom_id`, any of the above, `enabled?` | |
| `remove_zoom` | `zoom_id`, or `all_automatic: true` | |
| `set_camera` | `visible?`, `shape?`, `size?`, `position?`, `roundness?`, `mirrored?`, `background?` (`none`, `blur` + strength, `replace` + color or media, `remove`) | CAM-1, VE-13 |
| `add_camera_layout` | `range`, `layout` (`camera_only`, `screen_only`) | CAM-6 |
| `remove_camera_layout` | `layout_id` | |
| `set_background` | `fill` (color, gradient, image or video media), `padding?`, `corner_radius?`, `shadow?` | VE-6 |

### Sound, words and meaning

| Tool | Input | Notes |
|---|---|---|
| `set_audio` | `track` (`system`, `microphone`), `volume?`, `muted?` | VE-7 |
| `set_voice_cleanup` | `noise` (`off`, `min`, `medium`, `max`), `normalize?` | AU-1, AU-2 |
| `run_auto_edit` | `pacing` (`tight`, `natural`, `relaxed`), `kinds?` | Returns the suggestions by kind (progress) |
| `review_suggestions` | `ids` or `kinds`, `action` (`accept`, `reject`) | AE-7 |
| `correct_transcript` | `word_ids`, `text` | CAP-2 |
| `set_captions` | `enabled`, `style?`, `language?` | CAP-1, CAP-3 |
| `generate_chapters` | | Transcribes first if needed; the smart-editing provider (or section breaks) suggests chapters, a title and a summary; returns them (CH-1, CH-2) |
| `set_chapters` | `chapters` (`[{ start, title, description? }]`) | Replaces the list; the first starts at 0; starts less than 1 s apart are refused |
| `set_metadata` | `title?`, `summary?` | CH-2 |
| `set_cover` | `time?`, `title?` | Returns the cover as a JPEG (CH-4) |

### Imported media

| Tool | Input | Notes |
|---|---|---|
| `import_media` | `path` (a local file) | Copies it into the app (MD-1); returns the media ID |
| `place_clip` | `media_id`, `start`, `duration?`, `role` (`screen`, `full_frame`, `camera`), `fit?`, `crossfade?`, `clip_start?` | MD-2, MD-3 |
| `sync_clip` | `clip_id` | Sync by sound; returns offset and confidence (MD-5) |
| `use_camera_source` | `media_id`, `scope` (`everywhere`, `camera_only`, `ranges`), `ranges?` | MD-4 |
| `update_clip` / `remove_clip` | `clip_id`, fields | |

### Output and sharing

| Tool | Input | Notes |
|---|---|---|
| `export` | `format` (`mp4`, `gif`), `preset?` (`sharing`, `high`, …), `resolution?`, `fps?`, `burn_captions?`, `path?` | Returns the file's path (progress). No confirmation (AG-6) |
| `share` | `id`, `title?`, `summary?`, `access?` (`link`, `invited`), `invitees?` (names), `allow_download?`, `allow_comments?`, `highest?` (`2160p`, `1440p`, `1080p`) | **Asks the person in the app**, then returns the link as soon as it exists while the versions upload. `invitees` makes it invite-only and returns one personal link per name; nothing is sent to anyone. Passwords are set only in the app, so no secret passes through the agent |
| `update_share` | `id`, `title?`, `summary?`, `access?`, `allow_download?`, `allow_comments?`, `remove_password?`, `expires_in_days?` (0 removes it) | Changes the page without uploading again. **Asks the person in the app** when access, password, expiry, download or comments change; title and summary change without asking |
| `get_comments` | `id`, `since?` (ISO 8601) | The link, upload progress, and comments in edited seconds; comments on an earlier version say `earlier_version` (AG-8) |

## 6. Safety

- **Off by default;** Settings ▸ Agents turns it on and says what an agent can do, and that frames and transcripts it reads go to the agent's own model provider.
- **Stop** in the editor refuses further calls for that recording until resumed.
- **Sharing always asks:** `share`, and `update_share` when it changes who can watch, show an alert in the editor with the video, its access and any invitees, and wait (the Dock icon bounces). `declined` comes back if the person says no, closes the editor, or doesn't answer within 5 minutes.
- **No secrets cross the bridge:** tools never return AI keys, the sharing site's token, or file contents other than frames the agent asks for.
- **Files:** `import_media` reads only the path it's given, after checking it's a regular file the user can read; `export` writes only to the save folder or the path given.
- **No network listener** and a same-user socket (§2).

## 7. Example session

> "Tighten my last recording, zoom where I'm working, add captions, and export it for Slack."

1. `list_recordings { limit: 1 }` → the newest recording's ID.
2. `get_recording` and `get_contact_sheet` to see what it is.
3. `run_auto_edit { pacing: "natural" }` → 38 suggestions; `review_suggestions { kinds: ["pauses", "fillers"], action: "accept" }`; the agent reads the transcript around the 4 mistakes and accepts 3.
4. `auto_zoom {}` → 6 zooms; `get_frame` at two of them; `update_zoom` to switch one to Manual on a dialog.
5. `set_captions { enabled: true }`, `save {}`, `export { format: "mp4", preset: "sharing" }` → the file's path.

Every step shows in the open editor and can be undone one at a time.

## 8. Testing

- **Unit:** the `AgentTools` schemas round-trip; each tool's input checks; the edited-to-source time conversion against `Timeline` (cuts and speed changes).
- **Editor:** `AgentToolTests` drives `VideoEditorModel.runAgentCall` on a generated recording: each call is exactly one undo step named after the tool; times are edited times and snap at cuts; a refusal changes nothing; Stop refuses until Resume; frames and contact sheets are PNGs; clips land in edited time. `share` and `update_share` are covered by the Sharing suites (client, upload queue) and the package test; the confirmation alert is checked by hand with M12's QA.
- **Protocol:** a test pipes JSON-RPC into the helper (initialize, `tools/list`, a call) and checks the answers; manual runs with the MCP Inspector.

## 9. Open points

- Whether a small set of MCP **resources** (transcripts as text) helps agents more than tools alone; decide after real sessions.
- Tool names and grouping get one review pass with Claude Code on real recordings before M11 closes.
