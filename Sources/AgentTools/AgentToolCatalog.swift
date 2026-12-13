import AppCore
import Foundation

/// One agent tool: its name, what it does, and the JSON Schema of its input
/// (docs/AGENT-TOOLS.md §5). The helper lists these without the app; the app
/// implements them.
public struct AgentTool: Sendable {
    public enum Kind: Sendable {
        /// Reads only.
        case read
        /// Changes a recording's edit: one undo step per call (AG-5).
        case edit
        /// Writes outside the project (save, export) or opens windows.
        case output
    }

    public var name: String
    public var title: String
    public var description: String
    public var kind: Kind
    public var inputSchema: JSONValue

    /// Takes a recording `id`.
    public var needsRecording: Bool { inputSchema["properties"]?["id"] != nil }

    /// The MCP `Tool` object.
    public var definition: JSONValue {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": [
                "title": .string(title),
                "readOnlyHint": .bool(kind == .read),
                // Every edit is one undo step in the editor; nothing is lost.
                "destructiveHint": false,
                "idempotentHint": .bool(kind == .read),
                "openWorldHint": false,
            ],
        ]
    }
}

/// JSON Schema pieces for tool inputs.
enum Schema {
    static func object(_ properties: [(String, JSONValue)], required: [String] = []) -> JSONValue {
        var schema: JSONValue = ["type": "object", "properties": .object(properties.map { ($0.0, $0.1) })]
        if !required.isEmpty { schema = schema.setting("required", to: .array(required.map(JSONValue.string))) }
        return schema.setting("additionalProperties", to: false)
    }

    static func string(_ description: String) -> JSONValue {
        ["type": "string", "description": .string(description)]
    }

    static func choice(_ values: [String], _ description: String) -> JSONValue {
        ["type": "string", "enum": .array(values.map(JSONValue.string)), "description": .string(description)]
    }

    static func number(_ description: String, minimum: Double? = nil, maximum: Double? = nil) -> JSONValue {
        var schema: JSONValue = ["type": "number", "description": .string(description)]
        if let minimum { schema = schema.setting("minimum", to: .number(minimum)) }
        if let maximum { schema = schema.setting("maximum", to: .number(maximum)) }
        return schema
    }

    static func integer(_ description: String, minimum: Int? = nil, maximum: Int? = nil) -> JSONValue {
        var schema: JSONValue = ["type": "integer", "description": .string(description)]
        if let minimum { schema = schema.setting("minimum", to: .number(Double(minimum))) }
        if let maximum { schema = schema.setting("maximum", to: .number(Double(maximum))) }
        return schema
    }

    static func boolean(_ description: String) -> JSONValue {
        ["type": "boolean", "description": .string(description)]
    }

    static func array(_ items: JSONValue, _ description: String, minItems: Int? = nil) -> JSONValue {
        var schema: JSONValue = ["type": "array", "items": items, "description": .string(description)]
        if let minItems { schema = schema.setting("minItems", to: .number(Double(minItems))) }
        return schema
    }

    static let id = string("Recording ID from list_recordings, or the absolute path of a video file.")

    static func range(_ description: String) -> JSONValue {
        object([
            ("start", number("Seconds on the edited timeline (inclusive).", minimum: 0)),
            ("end", number("Seconds on the edited timeline (exclusive).", minimum: 0)),
        ], required: ["start", "end"])
        .setting("description", to: .string(description))
    }

    static func point(_ description: String) -> JSONValue {
        object([
            ("x", number("0 = left edge, 1 = right edge.", minimum: 0, maximum: 1)),
            ("y", number("0 = top edge, 1 = bottom edge.", minimum: 0, maximum: 1)),
        ], required: ["x", "y"])
        .setting("description", to: .string(description))
    }

    static let color = string("A color as #RRGGBB.")
}

public enum AgentToolCatalog {
    public static func tool(named name: String) -> AgentTool? { all.first { $0.name == name } }

    /// Guidance sent to the agent with the tool list.
    public static let instructions = """
    Pankapture edits screen recordings live in its video editor; the person can watch every change and undo it.
    - Start with list_recordings to find a recording's id, then get_recording or get_project.
    - Times are seconds on the edited timeline (what the editor's playhead and the exported video show). Edits that change the timeline return its new duration; re-read times after cutting.
    - Positions are 0…1 of the recorded frame, origin at the top left.
    - Look before you zoom or cut: get_contact_sheet, get_frame and get_transcript show what's there.
    - Each editing call is one undo step named "Agent: …"; undo steps back through the person's edits too.
    - If the person presses Stop in the editor, calls for that recording fail with `stopped` until they resume: ask them, don't retry.
    - save keeps the edit; export writes a video file.
    """

    public static let all: [AgentTool] = read + timeline + zoomAndCamera + soundAndWords + media + output

    // MARK: Find and read

    static let read: [AgentTool] = [
        AgentTool(name: "list_recordings", title: "List Recordings",
                  description: "Finds recordings in the capture history, newest first: by name or transcript text, date, tag, or folder.",
                  kind: .read, inputSchema: Schema.object([
                      ("query", Schema.string("Words in the name or the recognized text.")),
                      ("since", Schema.string("Only recordings made on or after this ISO 8601 date, like 2026-12-01.")),
                      ("tag", Schema.string("Only recordings with this tag.")),
                      ("folder", Schema.string("Only recordings in this library folder (its name).")),
                      ("limit", Schema.integer("How many to return (default 20).", minimum: 1, maximum: 100)),
                  ])),
        AgentTool(name: "get_recording", title: "Get Recording",
                  description: "A recording's durations (source and edited), size, frame rate, sound tracks, camera, transcript, and a count of each kind of edit.",
                  kind: .read, inputSchema: Schema.object([("id", Schema.id)], required: ["id"])),
        AgentTool(name: "get_project", title: "Get Edit State",
                  description: "The recording's full edit state in edited seconds: trim, cuts, speed changes, zooms, camera and layouts, background, sound, auto-edit suggestions, captions, imported media and clips. Use the IDs it returns to change things.",
                  kind: .read, inputSchema: Schema.object([("id", Schema.id)], required: ["id"])),
        AgentTool(name: "get_transcript", title: "Get Transcript",
                  description: "The transcript with times: words (with IDs, for cut and correct_transcript), sentences, or SRT. Transcribes the recording first if needed (macOS 26 or later).",
                  kind: .read, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("format", Schema.choice(["words", "sentences", "srt"], "Default: sentences.")),
                      ("include_removed", Schema.boolean("Include words that were cut, marked removed (default false).")),
                  ], required: ["id"])),
        AgentTool(name: "search_transcript", title: "Search Transcript",
                  description: "Where words are said: each match's times and word IDs.",
                  kind: .read, inputSchema: Schema.object([
                      ("id", Schema.id), ("text", Schema.string("Words to find, at most 50 (case and punctuation ignored).")),
                  ], required: ["id", "text"])),
        AgentTool(name: "get_activity", title: "Get Activity",
                  description: "What happened on screen while recording: clicks (with whether they hit an app, the menu bar, the Dock or a title bar), typing, scrolls, drags, app switches, and optionally the pointer's path. Times in edited seconds; positions 0…1 from the top left.",
                  kind: .read, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("range", Schema.range("Only this part of the edited timeline.")),
                      ("pointer_hz", Schema.integer("Pointer positions per second to include (0 = none, the default).", minimum: 0, maximum: 30)),
                  ], required: ["id"])),
        AgentTool(name: "get_frame", title: "Get Frame",
                  description: "A PNG of one moment: the edited output (zooms, camera, background), the screen alone, or the camera alone.",
                  kind: .read, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("time", Schema.number("Seconds on the edited timeline.", minimum: 0)),
                      ("layer", Schema.choice(["output", "screen", "camera"], "Default: output.")),
                      ("width", Schema.integer("Image width in pixels (default 1280).", minimum: 64, maximum: 1280)),
                  ], required: ["id", "time"])),
        AgentTool(name: "get_contact_sheet", title: "Get Contact Sheet",
                  description: "One PNG grid of evenly spaced frames of the edited output, each labeled with its time: a quick look at a whole recording or a part.",
                  kind: .read, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("range", Schema.range("Only this part (default: all of it).")),
                      ("count", Schema.integer("Frames (default 12).", minimum: 2, maximum: 36)),
                      ("width", Schema.integer("Sheet width in pixels (default 1280).", minimum: 320, maximum: 1600)),
                  ], required: ["id"])),
        AgentTool(name: "open_editor", title: "Open Editor",
                  description: "Opens the recording's editor (or brings it forward with focus: true). Other tools open it themselves, without taking focus.",
                  kind: .output, inputSchema: Schema.object([
                      ("id", Schema.id), ("focus", Schema.boolean("Bring Pankapture to the front (default false).")),
                  ], required: ["id"])),
    ]

    // MARK: Edit the timeline

    static let timeline: [AgentTool] = [
        AgentTool(name: "trim", title: "Trim",
                  description: "Moves the start and/or end of the video. Trimming the start shifts every later time.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("start", Schema.number("New start, in current edited seconds.", minimum: 0)),
                      ("end", Schema.number("New end, in current edited seconds.", minimum: 0)),
                  ], required: ["id"])),
        AgentTool(name: "cut", title: "Cut",
                  description: "Removes ranges of the video, by time or by transcript words. Joins get short audio fades. Ranges are read before any is cut.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("ranges", Schema.array(Schema.range("A part to remove."), "Parts to remove.")),
                      ("word_ranges", Schema.array(Schema.object([
                          ("from_word", Schema.integer("First word ID (from get_transcript).", minimum: 0)),
                          ("to_word", Schema.integer("Last word ID, included.", minimum: 0)),
                      ], required: ["from_word", "to_word"]), "Words to remove.")),
                  ], required: ["id"])),
        AgentTool(name: "restore", title: "Restore",
                  description: "Brings back footage that was cut at the joins inside a range.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("range", Schema.range("Joins inside this range are restored.")),
                  ], required: ["id", "range"])),
        AgentTool(name: "split", title: "Split",
                  description: "Splits the video at a moment, so the parts can be selected and cut separately in the editor.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("time", Schema.number("Seconds on the edited timeline.", minimum: 0)),
                  ], required: ["id", "time"])),
        AgentTool(name: "set_speed", title: "Set Speed",
                  description: "Plays a range faster or slower (1 = normal). Changes the edited duration.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("range", Schema.range("The part to change.")),
                      ("rate", Schema.number("0.25 to 8.", minimum: 0.25, maximum: 8)),
                  ], required: ["id", "range", "rate"])),
        AgentTool(name: "undo", title: "Undo",
                  description: "Undoes the editor's last steps, the person's edits included.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("steps", Schema.integer("Default 1.", minimum: 1, maximum: 50)),
                  ], required: ["id"])),
        AgentTool(name: "redo", title: "Redo",
                  description: "Redoes steps that were undone.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("steps", Schema.integer("Default 1.", minimum: 1, maximum: 50)),
                  ], required: ["id"])),
        AgentTool(name: "save", title: "Save",
                  description: "Saves the edit with the recording, as ⌘S does. The original video is never changed.",
                  kind: .output, inputSchema: Schema.object([("id", Schema.id)], required: ["id"])),
    ]

    // MARK: Zoom and camera

    static let zoomAndCamera: [AgentTool] = [
        AgentTool(name: "auto_zoom", title: "Auto Zoom",
                  description: "Suggests zooms where focused work happens (clicks that change something, typing, drags) and adds them. Replaces only automatic zooms nobody adjusted.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("sensitivity", Schema.choice(["fewer", "balanced", "more"], "How readily zooms are suggested.")),
                      ("replace", Schema.boolean("Replace earlier automatic zooms (default true); false keeps them.")),
                  ], required: ["id"])),
        AgentTool(name: "add_zoom", title: "Add Zoom",
                  description: "Zooms in over a range. auto follows the pointer; manual keeps a fixed area around center.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("range", Schema.range("When the zoom shows.")),
                      ("mode", Schema.choice(["auto", "manual"], "Default: auto.")),
                      ("scale", Schema.number("Zoom level, 1.1 to 5 (default: the project's, usually 2).", minimum: 1.1, maximum: 5)),
                      ("center", Schema.point("Where a manual zoom looks. Required for manual.")),
                      ("instant", Schema.boolean("Cut in and out instead of animating.")),
                  ], required: ["id", "range"])),
        AgentTool(name: "update_zoom", title: "Change Zoom",
                  description: "Changes a zoom (IDs from get_project).",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("zoom_id", Schema.string("The zoom's ID.")),
                      ("range", Schema.range("New range.")),
                      ("mode", Schema.choice(["auto", "manual"], "Follow the pointer or stay put.")),
                      ("scale", Schema.number("1.1 to 5.", minimum: 1.1, maximum: 5)),
                      ("center", Schema.point("Where a manual zoom looks.")),
                      ("instant", Schema.boolean("No animation.")),
                      ("enabled", Schema.boolean("false turns it off without deleting it.")),
                  ], required: ["id", "zoom_id"])),
        AgentTool(name: "remove_zoom", title: "Remove Zoom",
                  description: "Removes one zoom, or every automatic zoom.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("zoom_id", Schema.string("The zoom's ID.")),
                      ("all_automatic", Schema.boolean("Remove every automatic zoom instead.")),
                  ], required: ["id"])),
        AgentTool(name: "set_camera", title: "Set Camera",
                  description: "Changes the camera layer: whether it shows, shape, size, position, corners, mirroring, and background effect.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("visible", Schema.boolean("Show the camera.")),
                      ("shape", Schema.choice(["circle", "square", "rectangle"], "The camera's shape.")),
                      ("size", Schema.number("Width as a part of the video's shorter side, 0.08 to 1.", minimum: 0.08, maximum: 1)),
                      ("position", Schema.point("The camera's center on the recorded frame.")),
                      ("roundness", Schema.number("Corner rounding of square and rectangle, 0 to 0.5.", minimum: 0, maximum: 0.5)),
                      ("mirrored", Schema.boolean("Mirror the camera.")),
                      ("background", Schema.object([
                          ("effect", Schema.choice(["none", "blur", "replace", "remove"], "What happens behind the person.")),
                          ("strength", Schema.number("Blur amount, 0 to 1.", minimum: 0, maximum: 1)),
                          ("color", Schema.color),
                      ], required: ["effect"]).setting("description", to: "The camera's background effect.")),
                  ], required: ["id"])),
        AgentTool(name: "add_camera_layout", title: "Add Camera Layout",
                  description: "For a range, shows only the camera (camera_only) or only the screen (screen_only).",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("range", Schema.range("When the layout applies.")),
                      ("layout", Schema.choice(["camera_only", "screen_only"], "The layout.")),
                  ], required: ["id", "range", "layout"])),
        AgentTool(name: "remove_camera_layout", title: "Remove Camera Layout",
                  description: "Removes a camera layout (IDs from get_project).",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("layout_id", Schema.string("The layout's ID.")),
                  ], required: ["id", "layout_id"])),
        AgentTool(name: "set_background", title: "Set Background",
                  description: "The backdrop around the video: fill, padding, corner radius, shadow.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("fill", Schema.object([
                          ("kind", Schema.choice(["none", "color", "gradient"], "The fill.")),
                          ("color", Schema.color),
                          ("gradient", Schema.choice(["sunrise", "ocean", "meadow", "lavender", "ember", "graphite"], "A preset gradient.")),
                      ], required: ["kind"]).setting("description", to: "What fills the backdrop.")),
                      ("padding", Schema.number("Space around the video, 0 to 0.3 of the canvas' shorter side. Shows only with a fill.", minimum: 0, maximum: 0.3)),
                      ("corner_radius", Schema.number("Corner radius, 0 to 0.15 of the video's shorter side. Shows only with a fill.", minimum: 0, maximum: 0.15)),
                      ("shadow", Schema.boolean("A drop shadow under the video.")),
                  ], required: ["id"])),
    ]

    // MARK: Sound, words and meaning

    static let soundAndWords: [AgentTool] = [
        AgentTool(name: "set_audio", title: "Set Audio",
                  description: "A sound track's volume or mute.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("track", Schema.choice(["system", "microphone"], "Which track.")),
                      ("volume", Schema.number("0 to 1.", minimum: 0, maximum: 1)),
                      ("muted", Schema.boolean("Mute it.")),
                  ], required: ["id", "track"])),
        AgentTool(name: "set_voice_cleanup", title: "Set Voice Cleanup",
                  description: "Background-noise reduction and loudness normalization on the microphone.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("noise", Schema.choice(["off", "min", "medium", "max"], "Noise reduction.")),
                      ("normalize", Schema.boolean("Even loudness (−16 LUFS).")),
                  ], required: ["id"])),
        AgentTool(name: "run_auto_edit", title: "Run Auto-Edit",
                  description: "Finds pauses, filler words, repeats and mistakes and suggests cuts, which apply right away and can be reviewed. Transcribes first if needed (macOS 26 or later). Returns the suggestions by kind.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("pacing", Schema.choice(["tight", "natural", "relaxed"], "How much pause to keep (default: the last one used).")),
                  ], required: ["id"])),
        AgentTool(name: "review_suggestions", title: "Review Suggestions",
                  description: "Accepts or rejects auto-edit suggestions, by ID (from run_auto_edit or get_project) or by kind.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("ids", Schema.array(Schema.string("A suggestion ID."), "Suggestions to change.")),
                      ("kinds", Schema.array(Schema.choice(["pauses", "fillers", "repeats", "mistakes"], "A kind."), "Every suggestion of these kinds.")),
                      ("action", Schema.choice(["accept", "reject"], "Accept removes the footage; reject keeps it.")),
                  ], required: ["id", "action"])),
        AgentTool(name: "correct_transcript", title: "Correct Transcript",
                  description: "Replaces words of the transcript (captions use the corrected text).",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("from_word", Schema.integer("First word ID.", minimum: 0)),
                      ("to_word", Schema.integer("Last word ID, included.", minimum: 0)),
                      ("text", Schema.string("The corrected words.")),
                  ], required: ["id", "from_word", "to_word", "text"])),
        AgentTool(name: "set_captions", title: "Set Captions",
                  description: "Burned-in captions from the transcript: on or off, style, position, size.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("enabled", Schema.boolean("Show captions.")),
                      ("style", Schema.choice(["box", "outline", "highlight"], "Caption style.")),
                      ("position", Schema.choice(["bottom", "top"], "Where they show.")),
                      ("size", Schema.choice(["small", "medium", "large"], "Text size.")),
                  ], required: ["id", "enabled"])),
        AgentTool(name: "generate_chapters", title: "Generate Chapters",
                  description: "Suggests chapters, a title and a summary from the transcript (transcribing it first if needed) and replaces the chapters. Uses the provider set for smart editing, which gets only the transcript's text; without one, section breaks suggest untitled chapters.",
                  kind: .edit, inputSchema: Schema.object([("id", Schema.id)], required: ["id"])),
        AgentTool(name: "set_chapters", title: "Set Chapters",
                  description: "Replaces the chapters. The first one always starts at 0; an empty list removes them all. Exports and shared videos show them.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("chapters", Schema.array(Schema.object([
                          ("start", Schema.number("Seconds on the edited timeline.", minimum: 0)),
                          ("title", Schema.string("A short title, 2 to 6 words.")),
                          ("description", Schema.string("One line about what happens in it.")),
                      ], required: ["start", "title"]), "The chapters, in any order.")),
                  ], required: ["id", "chapters"])),
        AgentTool(name: "set_metadata", title: "Set Title and Summary",
                  description: "The video's title and summary, shown on its cover and its shared page.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("title", Schema.string("At most 90 characters.")),
                      ("summary", Schema.string("One to three sentences.")),
                  ], required: ["id"])),
        AgentTool(name: "set_cover", title: "Set Cover",
                  description: "The cover: a frame of the edited video under the title, date and duration, used as the shared video's poster and link preview. Without arguments, returns the current cover as a picture.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("time", Schema.number("The frame to use, in edited seconds.", minimum: 0)),
                      ("title", Schema.string("The video's title, which the cover shows.")),
                  ], required: ["id"])),
    ]

    // MARK: Imported media

    static let media: [AgentTool] = [
        AgentTool(name: "import_media", title: "Import Media",
                  description: "Copies a video, picture or GIF from this Mac into the recording's media. Returns its media ID.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("path", Schema.string("Absolute path of a local file.")),
                  ], required: ["id", "path"])),
        AgentTool(name: "place_clip", title: "Place Clip",
                  description: "Puts imported media on the timeline: in place of the screen, over the whole frame, or as the camera.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("media_id", Schema.string("From import_media or get_project.")),
                      ("start", Schema.number("Edited seconds where it starts.", minimum: 0)),
                      ("duration", Schema.number("Seconds (default: the whole video, or 4 s for a picture).", minimum: 0.3)),
                      ("role", Schema.choice(["screen", "full_frame", "camera"], "What it covers.")),
                      ("fit", Schema.choice(["fit", "fill"], "Letterbox or crop.")),
                      ("crossfade", Schema.number("Fade in and out, 0 to 1 s.", minimum: 0, maximum: 1)),
                      ("clip_start", Schema.number("Seconds into the video to start from (default 0).", minimum: 0)),
                  ], required: ["id", "media_id", "start", "role"])),
        AgentTool(name: "sync_clip", title: "Sync Clip",
                  description: "Lines a clip filmed at the same time up with the recording by matching their sound. Returns how sure it is.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("clip_id", Schema.string("The clip's ID.")),
                  ], required: ["id", "clip_id"])),
        AgentTool(name: "use_camera_source", title: "Use Camera Source",
                  description: "Makes an imported video the camera: everywhere, only where the camera fills the frame, or for ranges. Sync it with sync_clip if it was filmed at the same time.",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("media_id", Schema.string("An imported video.")),
                      ("scope", Schema.choice(["everywhere", "camera_only", "ranges"], "Where it replaces the webcam.")),
                      ("ranges", Schema.array(Schema.range("A range."), "For scope ranges.")),
                  ], required: ["id", "media_id", "scope"])),
        AgentTool(name: "update_clip", title: "Change Clip",
                  description: "Changes a clip (IDs from get_project).",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("clip_id", Schema.string("The clip's ID.")),
                      ("start", Schema.number("Moves the clip to start here.", minimum: 0)),
                      ("duration", Schema.number("New length in seconds.", minimum: 0.3)),
                      ("role", Schema.choice(["screen", "full_frame", "camera"], "What it covers.")),
                      ("fit", Schema.choice(["fit", "fill"], "Letterbox or crop.")),
                      ("crossfade", Schema.number("0 to 1 s.", minimum: 0, maximum: 1)),
                      ("sound", Schema.choice(["muted", "replaces_microphone"], "The clip's own sound.")),
                      ("push_in", Schema.boolean("Pictures slowly zoom in.")),
                  ], required: ["id", "clip_id"])),
        AgentTool(name: "remove_clip", title: "Remove Clip",
                  description: "Removes a clip from the timeline (the media stays imported).",
                  kind: .edit, inputSchema: Schema.object([
                      ("id", Schema.id), ("clip_id", Schema.string("The clip's ID.")),
                  ], required: ["id", "clip_id"])),
    ]

    // MARK: Output

    static let output: [AgentTool] = [
        AgentTool(name: "export", title: "Export",
                  description: "Exports the edited video to an MP4 or GIF file and returns its path. Without a path, it goes to the save folder.",
                  kind: .output, inputSchema: Schema.object([
                      ("id", Schema.id), ("format", Schema.choice(["mp4", "gif"], "File type.")),
                      ("preset", Schema.choice(["sharing", "high"], "sharing: at most 1080p and 30 fps; high: the editor's last settings at full quality.")),
                      ("resolution", Schema.choice(["original", "2160p", "1440p", "1080p", "720p"], "MP4 size.")),
                      ("fps", Schema.integer("Frames per second: 30 or 60 for MP4, 5 to 30 for GIF.", minimum: 5, maximum: 60)),
                      ("burn_captions", Schema.boolean("Draw captions into the video (default: the project's setting).")),
                      ("path", Schema.string("Absolute path of the file to write.")),
                  ], required: ["id", "format"])),
        AgentTool(name: "share", title: "Publish to Site",
                  description: "Uploads the edited video to the owner's sharing site, or replaces it at the same link if it's already shared. The app first asks the person to confirm, saying what will be shared and with whom; this waits for the answer. Returns the link as soon as it exists; the versions keep uploading (see get_comments for progress).",
                  kind: .output, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("title", Schema.string("The page's title (default: the video's title).")),
                      ("summary", Schema.string("One to three sentences (default: the video's summary).")),
                      ("access", Schema.choice(["link", "invited"], "link: anyone with the link; invited: only people with a personal link (default: Settings ▸ Sharing).")),
                      ("allow_download", Schema.boolean("Offer the 1080p MP4 for download.")),
                      ("allow_comments", Schema.boolean("Let viewers comment.")),
                      ("highest", Schema.choice(["2160p", "1440p", "1080p"], "The largest version to make.")),
                      ("invitees", Schema.array(Schema.string("A person's name."), "Makes the video invite-only and returns a personal link for each name; nothing is sent to them.")),
                  ], required: ["id"])),
        AgentTool(name: "update_share", title: "Update Published Video",
                  description: "Changes a shared video's title, summary or who can watch, without uploading again. Changing who can watch asks the person to confirm first.",
                  kind: .output, inputSchema: Schema.object([
                      ("id", Schema.id),
                      ("title", Schema.string("The page's title.")),
                      ("summary", Schema.string("One to three sentences.")),
                      ("access", Schema.choice(["link", "invited"], "link: anyone with the link; invited: only people with a personal link.")),
                      ("allow_download", Schema.boolean("Offer the 1080p MP4 for download.")),
                      ("allow_comments", Schema.boolean("Let viewers comment.")),
                      ("remove_password", Schema.boolean("Remove the video's password.")),
                      ("expires_in_days", Schema.integer("Days until the link stops working; 0 removes the expiry.", minimum: 0, maximum: 3650)),
                  ], required: ["id"])),
        AgentTool(name: "get_comments", title: "Get Comments",
                  description: "The shared video's link, upload progress and viewers' comments, each pinned to a moment in edited seconds (comments on an earlier version say so). Use them to fix the edit, then share again.",
                  kind: .read, inputSchema: Schema.object([
                      ("id", Schema.id), ("since", Schema.string("Only comments after this ISO 8601 time.")),
                  ], required: ["id"])),
    ]
}
