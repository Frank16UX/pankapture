import AgentTools
import AIProviders
import AppCore
import AutoEdit
import Foundation
import Transcription

/// Agent tools on the open editor (PRD §5.15, ADR-52). Every input is
/// checked before anything changes (AG-7), and each editing call is one
/// undo step named "Agent: <title>" (AG-5). Times are edited seconds
/// (`EditedTime`).
extension VideoEditorModel {
    typealias AgentProgressHandler = @Sendable (AgentProgress) -> Void

    /// How long the indicator stays after an agent's last call.
    static let agentPresenceLinger: Duration = .seconds(20)

    /// Every call to an editor whose Stop is pressed, `open_editor` included, fails with this.
    static let agentStoppedError = AgentError(.stopped, "The person pressed Stop in this editor. Ask them before going on; they can press Resume.")

    /// Runs one agent call with the indicator up, unless the person pressed
    /// Stop. Errors come back as the result, never thrown.
    func runAgentCall(_ tool: AgentTool, _ arguments: AgentArguments, progress: @escaping AgentProgressHandler) async -> AgentToolResult {
        guard !isAgentStopped else { return AgentToolResult(error: Self.agentStoppedError) }
        agentPresenceTask?.cancel()
        isAgentPresent = true
        agentActivity = tool.title
        defer {
            agentActivity = nil
            agentPresenceTask = Task { [weak self] in
                try? await Task.sleep(for: Self.agentPresenceLinger)
                guard !Task.isCancelled else { return }
                self?.isAgentPresent = false
            }
        }
        do {
            return try await performAgentTool(tool, arguments, progress: progress)
        } catch let error as AgentError {
            return AgentToolResult(error: error)
        } catch {
            return AgentToolResult(error: AgentError(.failed, error.localizedDescription))
        }
    }

    /// Stop in the indicator: later agent calls fail with `stopped`.
    func stopAgent() {
        isAgentStopped = true
        isAgentPresent = true
        agentPresenceTask?.cancel()
    }

    func resumeAgent() {
        isAgentStopped = false
        agentPresenceTask?.cancel()
        isAgentPresent = false
    }

    func performAgentTool(_ tool: AgentTool, _ a: AgentArguments, progress: @escaping AgentProgressHandler) async throws -> AgentToolResult {
        guard media != nil else { throw AgentError(.failed, loadError ?? "The recording isn't loaded.") }
        switch tool.name {
        // Read
        case "get_recording": return recordingSummary()
        case "get_project": return projectState()
        case "get_transcript":
            return try await transcriptResult(format: a.string("format") ?? "sentences", includeRemoved: a.bool("include_removed") ?? false,
                                              progress: progress)
        case "search_transcript": return try await searchTranscript(a.requiredString("text"), progress: progress)
        case "get_activity": return try activityResult(range: a.range("range"), pointerRate: a.integer("pointer_hz") ?? 0)
        case "get_frame": return try await frameResult(at: a.requiredNumber("time"), layer: a.string("layer") ?? "output", width: a.integer("width") ?? 1280)
        case "get_contact_sheet": return try await contactSheetResult(range: a.range("range"), count: a.integer("count") ?? 12, width: a.integer("width") ?? 1280)
        // Timeline
        case "trim": return try agentTrim(tool, a)
        case "cut": return try agentCut(tool, a)
        case "restore": return try agentRestore(tool, a)
        case "split": return try agentSplit(tool, a)
        case "set_speed": return try agentSetSpeed(tool, a)
        case "undo", "redo": return agentUndo(redo: tool.name == "redo", steps: a.integer("steps") ?? 1)
        case "save": return try agentSave()
        // Zoom and camera
        case "auto_zoom": return try await agentAutoZoom(tool, a)
        case "add_zoom": return try agentAddZoom(tool, a)
        case "update_zoom": return try agentUpdateZoom(tool, a)
        case "remove_zoom": return try agentRemoveZoom(tool, a)
        case "set_camera": return try agentSetCamera(tool, a)
        case "add_camera_layout": return try agentAddCameraLayout(tool, a)
        case "remove_camera_layout": return try agentRemoveCameraLayout(tool, a)
        case "set_background": return try agentSetBackground(tool, a)
        // Sound and words
        case "set_audio": return try agentSetAudio(tool, a)
        case "set_voice_cleanup": return try agentSetVoiceCleanup(tool, a)
        case "run_auto_edit": return try await agentRunAutoEdit(tool, a, progress: progress)
        case "review_suggestions": return try agentReviewSuggestions(tool, a)
        case "correct_transcript": return try agentCorrectTranscript(tool, a)
        case "set_captions": return try agentSetCaptions(tool, a)
        case "generate_chapters": return try await agentGenerateChapters(tool, progress: progress)
        case "set_chapters": return try agentSetChapters(tool, a)
        case "set_metadata": return try agentSetMetadata(tool, a)
        case "set_cover": return try await agentSetCover(tool, a)
        // Media
        case "import_media": return try await agentImportMedia(tool, a)
        case "place_clip": return try agentPlaceClip(tool, a)
        case "sync_clip": return try await agentSyncClip(tool, a)
        case "use_camera_source": return try agentUseCameraSource(tool, a)
        case "update_clip": return try agentUpdateClip(tool, a)
        case "remove_clip": return try agentRemoveClip(tool, a)
        // Output
        case "export": return try await agentExport(a, progress: progress)
        case "share": return try await agentShare(a)
        case "update_share": return try await agentUpdateShare(a)
        case "get_comments": return try await agentComments(a)
        default:
            throw AgentError(.unsupported, "\(tool.name) isn't something the editor does.")
        }
    }

    // MARK: Helpers

    var editedTime: EditedTime { EditedTime(project.timeline) }

    /// Applies `change` to a copy of the project, then as one undo step
    /// named after `tool`. A throw changes nothing. Returns whether the
    /// project changed.
    @discardableResult
    func agentEdit(_ tool: AgentTool, _ change: (inout VideoEditProject) throws -> Void) throws -> Bool {
        var updated = project
        try change(&updated)
        guard updated != project else { return false }
        asOneStep(named: tool.stepName) { edit { $0 = updated } }
        return true
    }

    /// The transcript the tools read: the project's (with corrections),
    /// else the one cached by an earlier analysis.
    func agentTranscript() -> Transcript? {
        project.transcript ?? TranscriptStore.load(for: sourceURL, language: autoEditLanguage)
    }

    /// The transcript, transcribing the recording first when there's none
    /// (AG-3) with the transcriber the editor would use. The project doesn't
    /// change; the transcript is cached as auto-edit's is, so it reuses it.
    func agentTranscriptOrTranscribe(progress: @escaping AgentProgressHandler) async throws -> Transcript {
        if let transcript = agentTranscript(), !transcript.words.isEmpty { return transcript }
        guard #available(macOS 26, *) else {
            throw AgentError(.unsupported, "This recording has no transcript, and transcribing needs macOS 26 or later.")
        }
        guard microphoneTrack != nil else { throw AgentError(.notFound, "This recording has no microphone track to transcribe.") }
        guard !isAutoEditRunning else { throw AgentError(.busy, "Auto-edit is transcribing this recording; ask again when it finishes.") }
        let url = sourceURL
        let language = autoEditLanguage
        let cloudService = aiSettings.cloudService(for: autoEditTranscriber)
        let cloudProviderID: String? = if case .cloud(let id, _) = autoEditTranscriber { id } else { nil }
        let work = Task.detached(priority: .userInitiated) { () async throws -> Transcript in
            // Read off the main actor: a key read can wait on a Keychain prompt (ADR-41).
            let cloud: CloudTranscription? = if let cloudService, let cloudProviderID {
                AISettings.cloudTranscription(service: cloudService.service, model: cloudService.model, providerID: cloudProviderID)
            } else {
                nil
            }
            if let cloudService, cloud == nil { throw ProviderError.missingKey(cloudService.service.name) }
            let prepared = try await AutoEditAnalyzer.prepare(recordingAt: url, language: language, cloud: cloud) { step in
                let message = switch step.stage {
                case .downloadingSpeechModel: "Downloading the speech model…"
                case .transcribing: "Transcribing…"
                case .readingAudio: "Reading the microphone…"
                case .analyzing, .askingModel: "Finishing…"
                }
                progress(AgentProgress(progress: step.fraction, total: 1, message: message))
            }
            try TranscriptStore.save(prepared.input.transcript, for: url)
            return prepared.input.transcript
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    func requireTranscript() throws -> Transcript {
        guard let transcript = agentTranscript(), !transcript.words.isEmpty else {
            throw AgentError(.notFound, "This recording has no transcript yet. get_transcript transcribes it (macOS 26 or later).")
        }
        return transcript
    }

    /// Words `from`…`to` of `words`, checked.
    func wordRange(_ from: Int, _ to: Int, in words: [TranscriptWord], field: String) throws -> ClosedRange<Int> {
        guard from <= to, words.indices.contains(from), words.indices.contains(to) else {
            throw AgentError(.outOfRange, "\(field): word IDs run from 0 to \(words.count - 1), with from_word first.")
        }
        return from...to
    }

    /// A summary that ends with the edited video's new length.
    func timelineResult(_ summary: String, _ structured: JSONValue = [:]) -> AgentToolResult {
        let duration = project.timeline.outputDuration
        return AgentToolResult("\(summary) The video is now \(duration.clockText) long.",
                               structured: structured.setting("duration", to: .number(duration.rounded3)))
    }

    func uuid(_ text: String, field: String) throws -> UUID {
        guard let id = UUID(uuidString: text) else { throw AgentError.invalid(field, "isn't an ID from get_project.") }
        return id
    }

    // MARK: Timeline

    func agentTrim(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard a.has("start") || a.has("end") else { throw AgentError.invalid("start", "give start, end, or both.") }
        let time = editedTime
        let start = try a.number("start").map { try time.source($0, field: "start") }
        let end = try a.number("end").map { try time.sourceEnd($0, field: "end") }
        if let from = a.number("start"), let to = a.number("end"), to <= from {
            throw AgentError.invalid("end", "must be after start.")
        }
        try agentEdit(tool) { project in
            if let start { project.setTrimStart(start) }
            if let end { project.setTrimEnd(end) }
        }
        return timelineResult("Trimmed.")
    }

    func agentCut(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        let time = editedTime
        var ranges: [TimeRange] = []
        for (index, value) in (a.array("ranges") ?? []).enumerated() {
            let field = "ranges[\(index)]"
            ranges.append(try time.sourceSpan(AgentArguments.range(value, at: field), field: field))
        }
        if let wordRanges = a.array("word_ranges"), !wordRanges.isEmpty {
            let words = try requireTranscript().words
            for (index, value) in wordRanges.enumerated() {
                let field = "word_ranges[\(index)]"
                let range = try wordRange((value["from_word"]?.numberValue ?? -1).clampedInt, (value["to_word"]?.numberValue ?? -1).clampedInt, in: words, field: field)
                guard let span = Self.sourceRange(ofWords: range, in: words) else { throw AgentError.invalid(field, "covers no words.") }
                ranges.append(span)
            }
        }
        guard !ranges.isEmpty else { throw AgentError.invalid("ranges", "give ranges or word_ranges.") }
        let before = project.timeline.outputDuration
        try agentEdit(tool) { project in
            for range in ranges where !project.addCut(range) {
                throw AgentError(.outOfRange, "That would leave less than \(VideoEditProject.minimumKeptDuration.agentText) s of video.")
            }
        }
        let removed = before - project.timeline.outputDuration
        return timelineResult("Cut \(ranges.count) part\(ranges.count == 1 ? "" : "s") (\(removed.agentText) s).",
                              ["removed_seconds": .number(removed.rounded3)])
    }

    func agentRestore(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard let range = try a.range("range") else { throw AgentError.invalid("range", "is required.") }
        let span = try editedTime.sourceSpan(range, field: "range")
        let before = project.timeline.outputDuration
        asOneStep(named: tool.stepName) { restore(span) }
        let added = project.timeline.outputDuration - before
        guard added > 1e-3 else { return timelineResult("Nothing was cut there.") }
        return timelineResult("Restored \(added.agentText) s.", ["restored_seconds": .number(added.rounded3)])
    }

    func agentSplit(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        let time = try editedTime.source(a.requiredNumber("time"), field: "time")
        try agentEdit(tool) { project in
            guard project.addSplit(at: time) else {
                throw AgentError(.outOfRange, "time: too close to the start, the end, a join or another split.")
            }
        }
        return timelineResult("Split the video.")
    }

    func agentSetSpeed(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard let range = try a.range("range") else { throw AgentError.invalid("range", "is required.") }
        let span = try editedTime.sourceSpan(range, field: "range")
        let rate = try a.requiredNumber("rate")
        try agentEdit(tool) { $0.setSpeed(rate, for: span) }
        return timelineResult(abs(rate - 1) < 1e-6 ? "Back to normal speed there." : "That part now plays at \(rate.agentText)×.")
    }

    func agentUndo(redo: Bool, steps: Int) -> AgentToolResult {
        var names: [String] = []
        for _ in 0..<steps {
            guard redo ? canRedo : canUndo else { break }
            names.append((redo ? redoActionName : undoActionName) ?? "an edit")
            if redo { self.redo() } else { undo() }
        }
        let verb = redo ? "Redid" : "Undid"
        guard !names.isEmpty else { return timelineResult(redo ? "There's nothing to redo." : "There's nothing to undo.") }
        return timelineResult("\(verb) \(names.joined(separator: ", ")).", ["steps": .number(Double(names.count))])
    }

    func agentSave() throws -> AgentToolResult {
        guard save() else { throw AgentError(.failed, saveError ?? "The edits couldn't be saved.") }
        return AgentToolResult("Saved the edits.", structured: ["saved": true])
    }

    // MARK: Zoom

    func agentAutoZoom(_ tool: AgentTool, _ a: AgentArguments) async throws -> AgentToolResult {
        guard canAutoZoom else {
            throw AgentError(.unsupported, "This recording has no clicks, typing or drags recorded, so there's nothing to zoom on. Use add_zoom.")
        }
        guard !isFindingZooms else { throw AgentError(.busy, "Auto zoom is already reading this recording.") }
        guard let activity = await zoomActivity() else { throw AgentError(.failed, "The recording's activity couldn't be read.") }
        var settings = project.effectiveZoomSettings
        if let sensitivity = a.string("sensitivity").flatMap(ZoomSensitivity.init(rawValue:)) { settings.sensitivity = sensitivity }
        let suggestions = AutoZoom.segments(for: activity, settings: settings, sourceDuration: duration, mode: newZoomMode)
        let replace = a.bool("replace") ?? true
        try agentEdit(tool) { project in
            project.zoomSettings = settings
            if replace {
                project.applyAutoZooms(suggestions)
            } else {
                let kept = project.zooms
                let added = suggestions.filter { suggestion in !kept.contains { $0.range.overlaps(suggestion.range) } }
                project.zooms = (kept + added).sorted { $0.range.start < $1.range.start }
            }
        }
        let automatic = project.zooms.filter(\.isAutomatic)
        return AgentToolResult("\(automatic.count) automatic zoom\(automatic.count == 1 ? "" : "s").",
                               structured: ["zooms": .array(automatic.map(zoomJSON))])
    }

    func agentAddZoom(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard let range = try a.range("range") else { throw AgentError.invalid("range", "is required.") }
        let span = try editedTime.sourceSpan(range, field: "range")
        let follows = (a.string("mode") ?? (pointerPath.isEmpty ? "manual" : "auto")) == "auto"
        if follows, pointerPath.isEmpty {
            throw AgentError(.unsupported, "This recording has no pointer path to follow. Use mode manual with a center.")
        }
        if !follows, a.point("center") == nil { throw AgentError.invalid("center", "is required for a manual zoom.") }
        let center = a.point("center") ?? pointerPath.location(at: span.start + 0.5) ?? CGPoint(x: 0.5, y: 0.5)
        let scale = a.number("scale") ?? project.effectiveZoomSettings.defaultScale
        let zoom = ZoomSegment(range: span, rect: ZoomSegment.rect(center: center, scale: scale),
                               mode: follows ? .follow : .fixed, isInstant: a.bool("instant") ?? false)
        try agentEdit(tool) { project in
            project.zooms.append(zoom)
            project.zooms.sort { $0.range.start < $1.range.start }
        }
        return AgentToolResult("Added a \(follows ? "pointer-following" : "fixed") zoom at \(scale.agentText)×.",
                               structured: ["zoom": zoomJSON(zoom)])
    }

    func agentUpdateZoom(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        let id = try uuid(a.requiredString("zoom_id"), field: "zoom_id")
        guard var zoom = project.zooms.first(where: { $0.id == id }) else { throw AgentError(.notFound, "zoom_id: no zoom has that ID.") }
        if let range = try a.range("range") { zoom.range = try editedTime.sourceSpan(range, field: "range") }
        if let mode = a.string("mode") {
            if mode == "auto", pointerPath.isEmpty { throw AgentError(.unsupported, "This recording has no pointer path to follow.") }
            zoom.mode = mode == "auto" ? .follow : .fixed
        }
        if a.has("scale") || a.has("center") {
            zoom.rect = ZoomSegment.rect(center: a.point("center") ?? zoom.center, scale: a.number("scale") ?? zoom.scale)
        }
        if let instant = a.bool("instant") { zoom.isInstant = instant }
        if let enabled = a.bool("enabled") { zoom.isEnabled = enabled }
        try agentEdit(tool) { $0.updateZoom(zoom) }
        let updated = project.zooms.first { $0.id == id }
        return AgentToolResult("Changed the zoom.", structured: ["zoom": updated.map(zoomJSON) ?? .null])
    }

    func agentRemoveZoom(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        if a.bool("all_automatic") == true {
            let count = project.zooms.filter(\.isAutomatic).count
            try agentEdit(tool) { $0.zooms.removeAll(where: \.isAutomatic) }
            return AgentToolResult("Removed \(count) automatic zoom\(count == 1 ? "" : "s").")
        }
        guard let text = a.string("zoom_id") else { throw AgentError.invalid("zoom_id", "give a zoom_id, or all_automatic: true.") }
        let id = try uuid(text, field: "zoom_id")
        guard project.zooms.contains(where: { $0.id == id }) else { throw AgentError(.notFound, "zoom_id: no zoom has that ID.") }
        try agentEdit(tool) { $0.removeZoom(id: id) }
        return AgentToolResult("Removed the zoom.")
    }

    // MARK: Camera and background

    func agentSetCamera(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard var camera = project.camera ?? (media?.camera != nil || project.hasCameraClips ? .standard : nil) else {
            throw AgentError(.unsupported, "This recording has no camera. use_camera_source makes an imported video the camera.")
        }
        if let visible = a.bool("visible") { camera.isVisible = visible }
        if let shape = a.string("shape") {
            camera.shape = switch shape {
            case "square": .square
            case "rectangle": .roundedRectangle
            default: .circle
            }
        }
        if let size = a.number("size") { camera.size = size }
        if let position = a.point("position") { camera.center = position }
        if let roundness = a.number("roundness") { camera.roundness = roundness }
        if let mirrored = a.bool("mirrored") { camera.isMirrored = mirrored }
        if let background = a.object("background") {
            camera.background.effect = background.string("effect").flatMap(CameraBackground.Effect.init(rawValue:)) ?? .none
            if let strength = background.number("strength") { camera.background.blurAmount = strength }
            if let color = try background.color("color") {
                camera.background.color = RGBAColor(red: color.red, green: color.green, blue: color.blue)
            }
        }
        try agentEdit(tool) { $0.camera = camera }
        return AgentToolResult("Changed the camera.", structured: ["camera": cameraJSON(camera)])
    }

    func agentAddCameraLayout(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard project.camera != nil else { throw AgentError(.unsupported, "This recording has no camera to lay out.") }
        guard let range = try a.range("range") else { throw AgentError.invalid("range", "is required.") }
        let span = try editedTime.sourceSpan(range, field: "range")
        let layout: CameraLayoutSegment.Layout = a.string("layout") == "screen_only" ? .hidden : .fullFrame
        var added: CameraLayoutSegment?
        try agentEdit(tool) { project in
            added = project.addCameraLayout(layout, at: span.start, duration: span.duration)
            guard added != nil else { throw AgentError(.outOfRange, "range: another camera layout is already there.") }
        }
        return AgentToolResult(layout == .fullFrame ? "The camera fills the frame there." : "Only the screen shows there.",
                               structured: ["layout": added.map(cameraLayoutJSON) ?? .null])
    }

    func agentRemoveCameraLayout(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        let id = try uuid(a.requiredString("layout_id"), field: "layout_id")
        guard project.cameraLayouts.contains(where: { $0.id == id }) else { throw AgentError(.notFound, "layout_id: no camera layout has that ID.") }
        try agentEdit(tool) { $0.removeCameraLayout(id: id) }
        return AgentToolResult("Removed the camera layout.")
    }

    func agentSetBackground(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        var background = project.background
        if let fill = a.object("fill") {
            switch fill.string("kind") {
            case "color":
                guard let color = try fill.color("color") else { throw AgentError.invalid("fill.color", "is required for a color fill.") }
                background.fill = .solid(RGBAColor(red: color.red, green: color.green, blue: color.blue))
            case "gradient":
                guard let preset = fill.string("gradient").flatMap(GradientPreset.init(rawValue:)) else {
                    throw AgentError.invalid("fill.gradient", "is required for a gradient fill.")
                }
                background.fill = .gradient(preset)
            default:
                background.fill = .none
            }
        }
        if let padding = a.number("padding") { background.padding = padding }
        if let radius = a.number("corner_radius") { background.cornerRadius = radius }
        if let shadow = a.bool("shadow") { background.shadow = shadow }
        try agentEdit(tool) { $0.background = background }
        return AgentToolResult("Changed the background.", structured: ["background": backgroundJSON(background)])
    }

    // MARK: Sound and words

    func agentSetAudio(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        let role: AudioRole = a.string("track") == "system" ? .system : .microphone
        guard audioTracks.contains(where: { $0.role == role }) else {
            throw AgentError(.notFound, "track: this recording has no \(role == .system ? "system sound" : "microphone") track.")
        }
        try agentEdit(tool) { project in
            var volume = role == .system ? project.trackVolumes.system : project.trackVolumes.microphone
            if let level = a.number("volume") { volume.volume = level }
            if let muted = a.bool("muted") { volume.isMuted = muted }
            if role == .system { project.trackVolumes.system = volume } else { project.trackVolumes.microphone = volume }
        }
        return AgentToolResult("Changed the \(role == .system ? "system sound" : "microphone").", structured: ["audio": audioJSON()])
    }

    func agentSetVoiceCleanup(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard microphoneTrack != nil else { throw AgentError(.notFound, "This recording has no microphone track.") }
        var voice = project.voice ?? VoiceProcessing()
        if let noise = a.string("noise").flatMap(VoiceProcessing.NoiseReduction.init(rawValue:)) { voice.noiseReduction = noise }
        if let normalize = a.bool("normalize") { voice.normalizes = normalize }
        try agentEdit(tool) { $0.voice = voice.isActive ? voice : nil }
        return AgentToolResult("Voice cleanup: noise \(voice.noiseReduction.rawValue), loudness \(voice.normalizes ? "evened" : "as recorded").",
                               structured: ["audio": audioJSON()])
    }

    func agentRunAutoEdit(_ tool: AgentTool, _ a: AgentArguments, progress: @escaping AgentProgressHandler) async throws -> AgentToolResult {
        guard isAutoEditAvailable else { throw AgentError(.unsupported, "Smart editing needs macOS 26 or later.") }
        guard !isAutoEditRunning else { throw AgentError(.busy, "Auto-edit is already running in this editor.") }
        runAutoEdit(pacing: a.string("pacing").flatMap(Pacing.init(rawValue:)), actionName: tool.stepName)
        guard let task = autoEditTask else { throw AgentError(.failed, "Auto-edit couldn't start.") }
        // Relays the stages while it runs.
        let relay = Task { [weak self] in
            while !Task.isCancelled {
                if case let .running(stage, fraction)? = self?.autoEditState {
                    progress(AgentProgress(progress: fraction ?? 0, total: 1, message: stage))
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        await task.value
        relay.cancel()
        if case let .failed(message) = autoEditState { throw AgentError(.failed, message) }
        guard let layer = project.autoEdit else { throw AgentError(.failed, "Auto-edit finished without suggestions.") }
        let counts = AutoEditGroup.allCases.map { "\($0.rawValue) \(layer.count(of: $0))" }.joined(separator: ", ")
        var summary = "Suggestions applied (\(counts)), judged by \(layer.judgedBy)."
        if let notice = autoEditNotice { summary += " \(notice)" }
        return timelineResult(summary, ["suggestions": suggestionsJSON(layer)])
    }

    func agentReviewSuggestions(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard var layer = project.autoEdit else { throw AgentError(.notFound, "There are no suggestions yet. run_auto_edit makes them.") }
        let accept = try a.requiredString("action") == "accept"
        let ids = a.array("ids")?.compactMap(\.stringValue) ?? []
        let kinds = (a.array("kinds") ?? []).compactMap { $0.stringValue.flatMap(AutoEditGroup.init(rawValue:)) }
        guard !ids.isEmpty || !kinds.isEmpty else { throw AgentError.invalid("ids", "give ids or kinds.") }
        var changed = 0
        func setPause(_ index: Int) {
            layer.pauses[index].keepsLength = !accept
            if !accept { layer.pauses[index].adjustedCut = nil }
            changed += 1
        }
        func setRemoval(_ index: Int) {
            layer.removals[index].isEnabled = accept
            layer.removals[index].isUserEdited = true
            changed += 1
        }
        for (position, id) in ids.enumerated() {
            if id.hasPrefix("pause-"), let number = Int(id.dropFirst(6)), let index = layer.pauses.firstIndex(where: { $0.id == number }) {
                setPause(index)
            } else if let uuid = UUID(uuidString: id), let index = layer.removals.firstIndex(where: { $0.id == uuid }) {
                setRemoval(index)
            } else {
                throw AgentError(.notFound, "ids[\(position)]: no suggestion has the ID \(id).")
            }
        }
        for kind in kinds {
            if accept { layer.groups.insert(kind) }
            if kind == .pauses {
                for index in layer.pauses.indices { setPause(index) }
            } else {
                for index in layer.removals.indices where layer.removals[index].group == kind { setRemoval(index) }
            }
        }
        try agentEdit(tool) { $0.autoEdit = layer }
        return timelineResult("\(accept ? "Accepted" : "Rejected") \(changed) suggestion\(changed == 1 ? "" : "s").",
                              ["suggestions": suggestionsJSON(layer)])
    }

    func agentCorrectTranscript(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        var transcript = try requireTranscript()
        let range = try wordRange(a.integer("from_word") ?? -1, a.integer("to_word") ?? -1, in: transcript.words, field: "from_word")
        let text = try a.requiredString("text")
        transcript.words = TranscriptEditing.correcting(transcript.words, range, to: text, alsoAt: [])
        try agentEdit(tool) { $0.transcript = transcript }
        return AgentToolResult("Corrected the transcript. Word IDs after these may have changed.",
                               structured: ["word_count": .number(Double(transcript.words.count))])
    }

    func agentSetCaptions(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        let enabled = a.bool("enabled") ?? true
        var captions = project.captions ?? CaptionSettings(isEnabled: false)
        captions.isEnabled = enabled
        if let style = a.string("style").flatMap(CaptionSettings.Style.init(rawValue:)) { captions.style = style }
        if let position = a.string("position").flatMap(CaptionSettings.Position.init(rawValue:)) { captions.position = position }
        if let size = a.string("size").flatMap(CaptionSettings.Size.init(rawValue:)) { captions.size = size }
        let transcript = enabled ? try requireTranscript() : nil
        try agentEdit(tool) { project in
            if project.transcript == nil, let transcript { project.transcript = transcript }
            project.captions = captions
        }
        return AgentToolResult(enabled ? "Captions are on." : "Captions are off.", structured: ["captions": captionsJSON(captions)])
    }

    // MARK: Output

    func agentExport(_ a: AgentArguments, progress: @escaping AgentProgressHandler) async throws -> AgentToolResult {
        guard !isExporting else { throw AgentError(.busy, "This editor is already exporting.") }
        let format: ExportFormat = try a.requiredString("format") == "gif" ? .gif : .mp4
        var settings = exportSettings
        settings.format = format
        switch a.string("preset") {
        case "sharing": settings.optimizeForSharing = true
        case "high":
            settings.optimizeForSharing = false
            settings.quality = .high
        default: break
        }
        if let resolution = a.string("resolution") {
            guard format == .mp4 else { throw AgentError.invalid("resolution", "is for MP4; a GIF's size comes from its width.") }
            settings.sizeMode = .resolution
            settings.resolution = switch resolution {
            case "2160p": .uhd4K
            case "1440p": .qhd1440
            case "1080p": .hd1080
            case "720p": .hd720
            default: .original
            }
        }
        if let fps = a.integer("fps") {
            if format == .mp4 {
                guard fps == 30 || fps == 60 else { throw AgentError.invalid("fps", "an MP4 plays at 30 or 60 fps.") }
                settings.frameRate = fps == 60 ? .fps60 : .fps30
            } else {
                guard (5...30).contains(fps) else { throw AgentError(.outOfRange, "fps: a GIF plays at 5 to 30 fps.") }
                settings.gif.fps = fps
            }
        }
        var exported = project
        if let burn = a.bool("burn_captions") {
            if burn, exported.transcript == nil { exported.transcript = try requireTranscript() }
            var captions = exported.captions ?? CaptionSettings(isEnabled: false)
            captions.isEnabled = burn
            exported.captions = captions
        }
        let destination = try a.string("path").map { try exportDestination($0, format: format) }
        guard let task = startExport(settings: settings, project: exported, to: destination,
                                     progress: { progress(AgentProgress(progress: $0, total: 1, message: "Exporting…")) }) else {
            throw AgentError(.failed, "The export couldn't start.")
        }
        await task.value
        switch exportState {
        case let .finished(result):
            let size = ByteCountFormatter.string(fromByteCount: result.byteCount, countStyle: .file)
            return AgentToolResult("Exported \(result.url.lastPathComponent) (\(size)).", structured: [
                "path": .string(result.url.path), "bytes": .number(Double(result.byteCount)),
                "duration": .number(result.duration.rounded3),
                "width": .number(result.pixelSize.width), "height": .number(result.pixelSize.height),
            ])
        case let .failed(message):
            throw AgentError(.failed, message)
        default:
            throw AgentError(.failed, "The export was cancelled.")
        }
    }

    /// A path an agent gave for an export: absolute, in a folder that
    /// exists, not over another file, with the format's extension.
    func exportDestination(_ path: String, format: ExportFormat) throws -> URL {
        guard path.hasPrefix("/") else { throw AgentError.invalid("path", "must be absolute.") }
        var url = URL(fileURLWithPath: path).standardizedFileURL
        if url.pathExtension.lowercased() != format.fileExtension { url.appendPathExtension(format.fileExtension) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AgentError.invalid("path", "its folder doesn't exist.")
        }
        guard !FileManager.default.fileExists(atPath: url.path) else { throw AgentError.invalid("path", "a file is already there.") }
        return url
    }
}

extension AgentTool {
    /// The undo step an editing call becomes (AG-5).
    var stepName: String { "Agent: \(title)" }
}
