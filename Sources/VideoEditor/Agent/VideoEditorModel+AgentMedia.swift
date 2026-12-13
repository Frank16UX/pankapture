import AgentTools
import AppCore
import Foundation

/// Agent tools for imported media (PRD §5.14, AG-4): import, place, sync,
/// camera source, change and remove clips. Clip ranges are source seconds
/// in the project; agents give edited seconds (`EditedTime`).
extension VideoEditorModel {
    func agentImportMedia(_ tool: AgentTool, _ a: AgentArguments) async throws -> AgentToolResult {
        let path = try a.requiredString("path")
        guard path.hasPrefix("/") else { throw AgentError.invalid("path", "must be absolute.") }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { throw AgentError(.notFound, "path: no file is there.") }
        guard MediaLibrary.canImport(url) else {
            throw AgentError(.unsupported, "path: Pankapture imports movies, pictures and GIFs.")
        }
        let item: MediaItem
        do {
            item = try await Task.detached(priority: .userInitiated) { try await MediaLibrary.importFile(url) }.value
        } catch {
            throw AgentError(.failed, "The file couldn't be imported: \(error.localizedDescription)")
        }
        try agentEdit(tool) { $0.addMedia(item) }
        return AgentToolResult("Imported \(item.name) (\(item.isMovie ? "\(item.duration.agentText) s video" : "picture")). Place it with place_clip.",
                               structured: ["media": mediaJSON(item)])
    }

    func agentPlaceClip(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        let item = try mediaItem(a.requiredString("media_id"), field: "media_id")
        let time = editedTime
        let editedStart = try a.requiredNumber("start")
        let start = try time.source(editedStart, field: "start")
        let role = try clipRole(a.requiredString("role"))
        let end = try a.number("duration").map { try time.sourceEnd(min(editedStart + $0, time.duration), field: "duration") }
        if let clipStart = a.number("clip_start") {
            guard item.isMovie else { throw AgentError.invalid("clip_start", "is for videos.") }
            guard clipStart < item.duration - MediaClip.minimumDuration else {
                throw AgentError(.outOfRange, "clip_start: the video is \(item.duration.agentText) s long.")
            }
        }
        var placed: MediaClip?
        try agentEdit(tool) { project in
            guard var clip = project.addClip(item, at: start, role: role) else {
                throw AgentError(.outOfRange, "start: another \(role == .camera ? "camera" : "screen") clip is already there, or there's no room.")
            }
            if let clipStart = a.number("clip_start") {
                clip.offset = clipStart
                clip.range.end = min(clip.range.end, clip.range.start + (item.duration - clipStart))
            }
            if let end { clip.range.end = min(clip.range.end, max(end, clip.range.start + MediaClip.minimumDuration)) }
            if let fit = a.string("fit") { clip.fit = fit == "fill" ? .fill : .fit }
            if let crossfade = a.number("crossfade") { clip.crossfade = crossfade }
            guard project.updateClip(clip) else { throw AgentError(.outOfRange, "The clip doesn't fit there.") }
            placed = project.clip(clip.id)
        }
        guard let placed else { throw AgentError(.failed, "The clip wasn't placed.") }
        return timelineResult("Placed \(item.name) as a \(role.title.lowercased()) clip.", ["clip": clipJSON(placed)])
    }

    func agentSyncClip(_ tool: AgentTool, _ a: AgentArguments) async throws -> AgentToolResult {
        let clip = try clip(a.requiredString("clip_id"))
        guard let item = project.mediaItem(clip.mediaID), item.isMovie, item.hasAudio else {
            throw AgentError(.unsupported, "clip_id: only a video with sound can be synced.")
        }
        guard microphoneTrack != nil else { throw AgentError(.unsupported, "The recording has no microphone to match against.") }
        guard syncingClipID == nil else { throw AgentError(.busy, "Another clip is being synced.") }
        syncingClipID = clip.id
        defer { syncingClipID = nil }
        let outcome = await syncClip(clip.id, actionName: tool.stepName)
        guard outcome.applied, let synced = project.clip(clip.id) else { throw AgentError(.failed, outcome.message) }
        return AgentToolResult(outcome.message, structured: [
            "clip": clipJSON(synced),
            "confidence": .number((outcome.match?.confidence ?? 0).rounded3),
            "rate": .number(outcome.match?.rate ?? 1),
        ])
    }

    func agentUseCameraSource(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        let item = try mediaItem(a.requiredString("media_id"), field: "media_id")
        guard item.isMovie else { throw AgentError.invalid("media_id", "the camera must be a video.") }
        let scope = try a.requiredString("scope")
        let time = editedTime
        var spans: [TimeRange] = []
        if scope == "ranges" {
            guard let ranges = a.array("ranges"), !ranges.isEmpty else { throw AgentError.invalid("ranges", "give the ranges for scope ranges.") }
            for (index, value) in ranges.enumerated() {
                let field = "ranges[\(index)]"
                spans.append(try time.sourceSpan(AgentArguments.range(value, at: field), field: field))
            }
        } else if a.has("ranges") {
            throw AgentError.invalid("ranges", "only goes with scope ranges.")
        }
        var placed: [MediaClip] = []
        try agentEdit(tool) { project in
            if spans.isEmpty {
                // The whole recording: replace the camera lane's clips of other media.
                project.clips.removeAll { $0.lane == .camera }
                guard var clip = project.addClip(item, at: 0, role: .camera) else {
                    throw AgentError(.failed, "The camera clip couldn't be placed.")
                }
                clip.cameraScope = scope == "camera_only" ? .whenFull : .always
                _ = project.updateClip(clip)
                project.extendClip(id: clip.id)
                if let clip = project.clip(clip.id) { placed.append(clip) }
            } else {
                for (index, span) in spans.enumerated() {
                    guard var clip = project.addClip(item, at: span.start, role: .camera) else {
                        throw AgentError(.outOfRange, "ranges[\(index)]: another camera clip is already there.")
                    }
                    clip.range.end = min(clip.range.end, max(span.end, clip.range.start + MediaClip.minimumDuration))
                    guard project.updateClip(clip) else { throw AgentError(.outOfRange, "ranges[\(index)]: the clip doesn't fit there.") }
                    if let clip = project.clip(clip.id) { placed.append(clip) }
                }
            }
            if var camera = project.camera, !camera.isVisible {
                camera.isVisible = true
                project.camera = camera
            }
        }
        let note = item.hasAudio && microphoneTrack != nil ? " If it was filmed at the same time, sync_clip lines it up." : ""
        return AgentToolResult("\(item.name) is now the camera\(scope == "camera_only" ? " where the camera fills the frame" : "").\(note)",
                               structured: ["clips": .array(placed.map(clipJSON))])
    }

    func agentUpdateClip(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        var clip = try clip(a.requiredString("clip_id"))
        let time = editedTime
        if let start = a.number("start") {
            let source = try time.source(start, field: "start")
            clip.range = TimeRange(start: source, end: source + clip.range.duration)
        }
        if let duration = a.number("duration") {
            let editedStart = time.edited(clip.range.start)
            let end = try time.sourceEnd(min(editedStart + duration, time.duration), field: "duration")
            clip.range.end = max(end, clip.range.start + MediaClip.minimumDuration)
        }
        if let role = a.string("role") { clip.role = try clipRole(role) }
        if let fit = a.string("fit") { clip.fit = fit == "fill" ? .fill : .fit }
        if let crossfade = a.number("crossfade") { clip.crossfade = crossfade }
        if let sound = a.string("sound") {
            guard project.mediaItem(clip.mediaID)?.hasAudio == true else { throw AgentError.invalid("sound", "this clip has no sound.") }
            clip.sound = sound == "replaces_microphone" ? .replacesMicrophone : .muted
        }
        if let pushIn = a.bool("push_in") {
            guard project.mediaItem(clip.mediaID)?.isMovie == false else { throw AgentError.invalid("push_in", "is for pictures.") }
            clip.pushIn = pushIn
        }
        try agentEdit(tool) { project in
            guard project.updateClip(clip) else {
                throw AgentError(.outOfRange, "The clip doesn't fit: it would overlap another clip, run past its video or the recording, or be shorter than \(MediaClip.minimumDuration.agentText) s.")
            }
        }
        return timelineResult("Changed the clip.", ["clip": project.clip(clip.id).map(clipJSON) ?? .null])
    }

    func agentRemoveClip(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        let clip = try clip(a.requiredString("clip_id"))
        try agentEdit(tool) { $0.removeClip(id: clip.id) }
        return AgentToolResult("Removed the clip. Its media stays imported.")
    }

    // MARK: Helpers

    func mediaItem(_ text: String, field: String) throws -> MediaItem {
        let id = try uuid(text, field: field)
        guard let item = project.mediaItem(id) else { throw AgentError(.notFound, "\(field): no imported media has that ID.") }
        return item
    }

    func clip(_ text: String) throws -> MediaClip {
        let id = try uuid(text, field: "clip_id")
        guard let clip = project.clip(id) else { throw AgentError(.notFound, "clip_id: no clip has that ID.") }
        return clip
    }

    func clipRole(_ text: String) throws -> MediaClip.Role {
        switch text {
        case "screen": .screen
        case "full_frame": .fullFrame
        case "camera": .camera
        default: throw AgentError.invalid("role", "use screen, full_frame or camera.")
        }
    }
}
