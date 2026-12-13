---
name: pankapture-editing
description: Edits screen recordings in Pankapture's video editor through its MCP tools. Use when the person asks to tighten, trim, cut, zoom, caption, add b-roll or a camera, or export a Pankapture recording, or names a recording they made with Pankapture.
---

# Editing recordings in Pankapture

Pankapture's tools edit a recording live in its editor on this Mac. The person can watch every change and undo any of it with ⌘Z, so work in visible steps and say what each one did.

## Ground rules

- **Find, then look.** `list_recordings` gives IDs (newest first). Before changing anything, read `get_recording`, then `get_contact_sheet` for the whole video. Read `get_transcript` when the edit depends on what is said.
- **Times are edited seconds**: what the editor's playhead and the export show. A cut shortens everything after it, so read times again (`get_project`, `get_transcript`) after any call that returns a new `duration`. Don't reuse times from before a cut.
- **Positions are 0…1 of the recorded frame, from the top left.**
- **Look before you zoom or cut on screen content.** `get_frame` at the moment you're about to change. With no activity log, `get_activity` returns `not_found`; use frames.
- **One idea per call.** Each editing call is one undo step named "Agent: …". Several small calls are easier for the person to review and undo than one large one.
- **Errors say what to fix.** `out_of_range` and `invalid_argument` name the field; correct it and retry once. `stopped` means the person pressed Stop in the editor: stop and ask them. Don't retry. `not_enabled` means agent tools are off in Pankapture ▸ Settings ▸ Agents: tell the person.
- **Save at the end** (`save`) unless the person said not to. `export` writes a file; it doesn't share anything.
- **Never share or upload without the person asking in this conversation.**
- **Finish with a summary**: what changed, with edited times, the new length, and how to undo ("⌘Z in the editor steps back one change at a time").

## Recipes

### Tighten a walkthrough

1. `run_auto_edit` (pacing `natural`; `tight` for short demos, `relaxed` for teaching). It transcribes first if needed, and its suggestions apply right away.
2. Read the suggestions it returns. Pauses and fillers are usually right. Read `get_transcript` around each repeat and mistake before keeping it: a repeat can be deliberate emphasis.
3. `review_suggestions` with `action: reject` for the ones to keep in the video (IDs from the result or `get_project`).
4. For anything else to remove, `search_transcript` for the words, then `cut` with `word_ranges`.

### Zoom pass

1. `auto_zoom`. It zooms where focused work happens (clicks that change something, typing, drags) and follows the pointer.
2. `get_frame` (layer `output`) in the middle of each zoom. If the area that matters is off-center, or the pointer wanders, `update_zoom` with `mode: manual` and a `center`.
3. Remove zooms that interrupt reading or come too often (`remove_zoom`). Under one zoom every 8–10 seconds usually reads well.
4. For a moment auto zoom missed, `add_zoom` over 2–5 s with `scale` 1.6–2.5.

### Camera and b-roll

- Camera layer: `set_camera` (shape, `size` as a part of the video's shorter side, `position` on the frame). Keep it off the area where the work happens: check with `get_frame`.
- Talking-head moments: `add_camera_layout` with `camera_only` over the range; `screen_only` where the camera distracts.
- A separate camera video filmed at the same time: `import_media`, `use_camera_source` (scope `everywhere`), then `sync_clip` to line it up by sound. Report the confidence it returns.
- B-roll and pictures: `import_media`, then `place_clip` with role `screen` (replaces the screen) or `full_frame` (covers everything), with `crossfade` around 0.3 s.

### Captions

1. `get_transcript` and skim it for misheard names and terms. Fix them with `correct_transcript` (word IDs from `get_transcript` with format `words`).
2. `set_captions` with `enabled: true`. Default style `box`, position `bottom`; use `top` when the bottom of the screen holds the content.

### Prepare to share

1. Check the start and end: `get_frame` at 0 and at the last second. `trim` dead air.
2. `set_voice_cleanup` (`noise: medium`, `normalize: true`) when there's a microphone.
3. `save`, then `export` with `format: mp4` and `preset: sharing` (1080p at most, 30 fps) unless the person asked for something else. GIF only for short clips: `fps` 10–15.
4. Give the person the exported file's path.
