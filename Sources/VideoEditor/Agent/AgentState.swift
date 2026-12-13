import AgentTools
import AppCore
import AutoEdit
import Foundation
import Transcription

/// What agents read (AG-2): the recording, its edit state, transcript and
/// activity, in edited seconds. Something that no longer plays (cut away)
/// shows where its join is, as `cut_at`.
extension VideoEditorModel {
    // MARK: Recording and project

    func recordingSummary() -> AgentToolResult {
        let time = editedTime
        let name = sourceURL.deletingPathExtension().lastPathComponent
        var facts = ["\(time.duration.clockText) long (\(duration.clockText) recorded)"]
        var structured: JSONValue = [
            "name": .string(name),
            "path": .string(sourceURL.path),
            "duration": .number(time.duration.rounded3),
            "source_duration": .number(duration.rounded3),
        ]
        if let media {
            facts.append("\(Int(media.size.width)) × \(Int(media.size.height)) at \(Int(media.frameRate.rounded())) fps")
            structured = structured
                .setting("width", to: .number(media.size.width))
                .setting("height", to: .number(media.size.height))
                .setting("fps", to: .number(media.frameRate.rounded3))
        }
        let sound = audioTracks.map { $0.role == .system ? "system sound" : "microphone" }
        facts.append(sound.isEmpty ? "no sound" : sound.joined(separator: " and "))
        structured = structured.setting("audio", to: .array(audioTracks.map { ["track": .string($0.role.rawValue), "label": .string($0.label)] }))
        let hasCamera = media?.camera != nil || project.hasCameraClips
        if hasCamera { facts.append("camera") }
        structured = structured.setting("camera", to: [
            "recorded": .bool(media?.camera != nil),
            "camera_clips": .number(Double(project.clips(in: .camera).count)),
        ])
        if let transcript = agentTranscript() {
            facts.append("transcript of \(transcript.words.count) words")
            structured = structured.setting("transcript", to: [
                "words": .number(Double(transcript.words.count)),
                "language": .string(transcript.localeIdentifier),
                "corrected": .bool(project.transcript != nil),
            ])
        } else {
            structured = structured.setting("transcript", to: .null)
        }
        if let sidecar {
            structured = structured.setting("activity", to: [
                "clicks": .number(Double(sidecar.clicks.count)),
                "typing": .number(Double(sidecar.typing.count)),
                "scrolls": .number(Double(sidecar.scrolls.count)),
                "drags": .number(Double(sidecar.drags.count)),
                "app_switches": .number(Double(sidecar.appSwitches.count)),
                "pointer_path": .bool(!pointerPath.isEmpty),
            ])
        } else {
            structured = structured.setting("activity", to: .null)
        }
        structured = structured
            .setting("edits", to: [
                "cuts": .number(Double(project.cuts.count)),
                "speed_changes": .number(Double(project.speedSegments.count)),
                "zooms": .number(Double(project.zooms.count)),
                "camera_layouts": .number(Double(project.cameraLayouts.count)),
                "clips": .number(Double(project.clips.count)),
                "suggestions": .number(Double((project.autoEdit?.pauses.count ?? 0) + (project.autoEdit?.removals.count ?? 0))),
                "captions": .bool(project.captions?.isEnabled == true),
            ])
            .setting("chapters", to: chaptersJSON())
            .setting("metadata", to: metadataJSON())
            .setting("unsaved_changes", to: .bool(hasUnsavedChanges))
        return AgentToolResult("\(name): \(facts.joined(separator: ", ")).", structured: structured)
    }

    func projectState() -> AgentToolResult {
        let time = editedTime
        let trimmedStart = project.trim.start
        let trimmedEnd = project.sourceDuration - project.trim.end
        let structured: JSONValue = [
            "duration": .number(time.duration.rounded3),
            "source_duration": .number(duration.rounded3),
            "trimmed": ["start_seconds": .number(trimmedStart.rounded3), "end_seconds": .number(trimmedEnd.rounded3)],
            "cuts": .array(project.cuts.map { cut in
                ["cut_at": .number(time.edited(cut.start).rounded3), "seconds": .number(cut.duration.rounded3)]
            }),
            "splits": .array(project.visibleSplits.map { .number(time.edited($0).rounded3) }),
            "speed": .array(project.speedSegments.map { segment in
                placed(segment.range, ["rate": .number(segment.rate)])
            }),
            "zooms": .array(project.zooms.map(zoomJSON)),
            "zoom_settings": [
                "sensitivity": .string(project.effectiveZoomSettings.sensitivity.rawValue),
                "scale": .number(project.effectiveZoomSettings.defaultScale.rounded3),
            ],
            "camera": project.camera.map(cameraJSON) ?? .null,
            "camera_layouts": .array(project.cameraLayouts.map(cameraLayoutJSON)),
            "background": backgroundJSON(project.background),
            "audio": audioJSON(),
            "suggestions": project.autoEdit.map(suggestionsJSON) ?? .null,
            "captions": project.captions.map(captionsJSON) ?? .null,
            "media": .array(project.media.map(mediaJSON)),
            "clips": .array(project.clips.map(clipJSON)),
            "chapters": chaptersJSON(),
            "metadata": metadataJSON(),
            "undo": undoActionName.map(JSONValue.string) ?? (canUndo ? "an edit" : .null),
            "redo": redoActionName.map(JSONValue.string) ?? (canRedo ? "an edit" : .null),
            "unsaved_changes": .bool(hasUnsavedChanges),
        ]
        let counts = [
            project.cuts.isEmpty ? nil : "\(project.cuts.count) cut\(project.cuts.count == 1 ? "" : "s")",
            project.zooms.isEmpty ? nil : "\(project.zooms.count) zoom\(project.zooms.count == 1 ? "" : "s")",
            project.clips.isEmpty ? nil : "\(project.clips.count) clip\(project.clips.count == 1 ? "" : "s")",
            project.autoEdit == nil ? nil : "auto-edit suggestions",
            project.captions?.isEnabled == true ? "captions" : nil,
            project.chapters.isEmpty ? nil : "\(placedChapters.count) chapters",
        ].compactMap { $0 }
        let summary = "The edit is \(time.duration.clockText) long" + (counts.isEmpty ? ", with no edits yet." : ": \(counts.joined(separator: ", ")).")
        return AgentToolResult(summary, structured: structured)
    }

    // MARK: Transcript

    func transcriptResult(format: String, includeRemoved: Bool, progress: @escaping AgentProgressHandler) async throws -> AgentToolResult {
        let transcript = try await agentTranscriptOrTranscribe(progress: progress)
        let words = transcript.words
        let timeline = editedTime.timeline
        switch format {
        case "srt":
            let srt = CaptionBuilder.srt(CaptionBuilder.cues(words: words, timeline: timeline))
            return AgentToolResult(srt.isEmpty ? "None of the words play in the edit." : srt)
        case "words":
            let items: [JSONValue] = words.indices.compactMap { index in
                let word = words[index]
                let plays = Self.plays(word, in: timeline)
                guard plays || includeRemoved else { return nil }
                var item: JSONValue = ["id": .number(Double(index)), "text": .string(word.text)]
                if plays, let range = editedTime.edited(word.range) {
                    item = item.setting("start", to: range["start"] ?? .null).setting("end", to: range["end"] ?? .null)
                } else {
                    item = item.setting("removed", to: true).setting("cut_at", to: .number(editedTime.edited(word.start).rounded3))
                }
                return item
            }
            return AgentToolResult("\(items.count) words with IDs and edited times.", structured: ["words": .array(items)])
        default:
            let sentences = Self.sentences(words, timeline: timeline, includeRemoved: includeRemoved)
            let items: [JSONValue] = sentences.map { sentence in
                var item: JSONValue = [
                    "from_word": .number(Double(sentence.words.lowerBound)),
                    "to_word": .number(Double(sentence.words.upperBound)),
                    "text": .string(sentence.text),
                ]
                if sentence.isRemoved {
                    item = item.setting("removed", to: true).setting("cut_at", to: .number(editedTime.edited(words[sentence.words.lowerBound].start).rounded3))
                } else {
                    item = item.setting("start", to: .number(editedTime.edited(words[sentence.words.lowerBound].start).rounded3))
                        .setting("end", to: .number(editedTime.edited(words[sentence.words.upperBound].end).rounded3))
                }
                return item
            }
            return AgentToolResult("\(items.count) sentences (\(words.count) words).", structured: ["sentences": .array(items)])
        }
    }

    /// Most words `search_transcript` looks for at once.
    static let searchWordLimit = 50

    func searchTranscript(_ text: String, progress: @escaping AgentProgressHandler) async throws -> AgentToolResult {
        let words = try await agentTranscriptOrTranscribe(progress: progress).words
        let query = text.split(whereSeparator: \.isWhitespace).map { TranscriptWord.bare(String($0)) }.filter { !$0.isEmpty }
        guard !query.isEmpty else { throw AgentError.invalid("text", "give at least one word.") }
        // Each position compares up to `query.count` words: a short phrase keeps the search linear.
        guard query.count <= Self.searchWordLimit else {
            throw AgentError.invalid("text", "search for at most \(Self.searchWordLimit) words.")
        }
        let bare = words.map(\.bare)
        let timeline = editedTime.timeline
        var matches: [JSONValue] = []
        var index = 0
        while index + query.count <= bare.count, matches.count < 100 {
            guard bare[index..<(index + query.count)].elementsEqual(query) else {
                index += 1
                continue
            }
            let range = index...(index + query.count - 1)
            let found = words[range]
            let source = TimeRange(start: found.first!.start, end: found.last!.end)
            var match: JSONValue = [
                "from_word": .number(Double(range.lowerBound)),
                "to_word": .number(Double(range.upperBound)),
                "text": .string(found.map(\.text).joined(separator: " ")),
            ]
            if found.contains(where: { Self.plays($0, in: timeline) }), let edited = editedTime.edited(source) {
                match = match.setting("start", to: edited["start"] ?? .null).setting("end", to: edited["end"] ?? .null)
            } else {
                match = match.setting("removed", to: true).setting("cut_at", to: .number(editedTime.edited(source.start).rounded3))
            }
            matches.append(match)
            index += query.count
        }
        let summary = matches.isEmpty ? "“\(text)” isn't in the transcript." : "\(matches.count) match\(matches.count == 1 ? "" : "es")."
        return AgentToolResult(summary, structured: ["matches": .array(matches)])
    }

    /// The word's middle plays in the edit.
    nonisolated static func plays(_ word: TranscriptWord, in timeline: Timeline) -> Bool {
        timeline.outputTime(forSource: (word.start + word.end) / 2) != nil
    }

    struct Sentence {
        var words: ClosedRange<Int>
        var text: String
        var isRemoved: Bool
    }

    /// Words grouped at sentence ends, long silences and cuts.
    nonisolated static func sentences(_ words: [TranscriptWord], timeline: Timeline, includeRemoved: Bool) -> [Sentence] {
        var sentences: [Sentence] = []
        var start: Int?
        func close(_ end: Int) {
            guard let first = start else { return }
            let removed = !plays(words[first], in: timeline)
            if !removed || includeRemoved {
                sentences.append(Sentence(words: first...end, text: words[first...end].map(\.text).joined(separator: " "), isRemoved: removed))
            }
            start = nil
        }
        for index in words.indices {
            if let first = start, plays(words[first], in: timeline) != plays(words[index], in: timeline) { close(index - 1) }
            if start == nil { start = index }
            let isLast = index == words.count - 1
            let endsSentence = words[index].text.last.map { ".?!…。？！".contains($0) } ?? false
            let longPause = !isLast && words[index + 1].start - words[index].end > 1
            if isLast || endsSentence || longPause { close(index) }
        }
        return sentences
    }

    // MARK: Activity

    func activityResult(range: (start: Double, end: Double)?, pointerRate: Int) throws -> AgentToolResult {
        guard let sidecar else {
            throw AgentError(.notFound, "This recording has no activity log: it was imported or recorded before activity was saved.")
        }
        let time = editedTime
        let timeline = time.timeline
        let window = range.map { TimeRange(start: $0.start, end: min($0.end, time.duration)) } ?? TimeRange(start: 0, end: time.duration)
        func at(_ source: Double) -> Double? {
            guard let edited = timeline.outputTime(forSource: source), window.contains(edited) || edited == window.end else { return nil }
            return edited.rounded3
        }
        func span(_ start: Double, _ end: Double) -> JSONValue? {
            guard let edited = time.edited(TimeRange(start: start, end: end)),
                  let from = edited["start"]?.numberValue, let to = edited["end"]?.numberValue,
                  from < window.end, to > window.start else { return nil }
            return edited
        }
        func point(_ location: CGPoint) -> JSONValue { ["x": .number(Double(location.x).rounded3), "y": .number(Double(location.y).rounded3)] }

        let clicks: [JSONValue] = sidecar.clicks.compactMap { click in
            guard let edited = at(click.time) else { return nil }
            let place = switch click.context {
            case .content: "app"
            case .menuBar: "menu_bar"
            case .dock: "dock"
            case .titleBar: "title_bar"
            case nil: "unknown"
            }
            return ["time": .number(edited), "position": point(click.location), "where": .string(place),
                    "right_click": .bool(click.isRightClick), "switched_app": .bool(click.onlyActivates)]
        }
        let typing: [JSONValue] = sidecar.typing.compactMap { span($0.start, $0.end) }
        let scrolls: [JSONValue] = sidecar.scrolls.compactMap { scroll in
            span(scroll.start, scroll.end).map { ["range": $0, "position": point(scroll.location), "distance": .number(scroll.distance.rounded3)] }
        }
        let drags: [JSONValue] = sidecar.drags.compactMap { drag in
            span(drag.start, drag.end).map { ["range": $0, "from": point(drag.from), "to": point(drag.to)] }
        }
        let switches: [JSONValue] = sidecar.appSwitches.compactMap { change in
            at(change.time).map { ["time": .number($0), "app": change.bundleID.map(JSONValue.string) ?? .null] }
        }
        var structured: JSONValue = [
            "clicks": .array(clicks), "typing": .array(typing), "scrolls": .array(scrolls),
            "drags": .array(drags), "app_switches": .array(switches),
        ]
        if pointerRate > 0 {
            guard !pointerPath.isEmpty else { throw AgentError(.notFound, "pointer_hz: this recording has no pointer path.") }
            let step = 1 / Double(pointerRate)
            let count = min(3000, Int(window.duration / step) + 1)
            let samples: [JSONValue] = (0..<count).compactMap { index in
                let edited = window.start + Double(index) * step
                guard let location = pointerPath.location(at: timeline.sourceTime(forOutput: edited)) else { return nil }
                return ["time": .number(edited.rounded3), "x": .number(Double(location.x).rounded3), "y": .number(Double(location.y).rounded3)]
            }
            structured = structured.setting("pointer", to: .array(samples))
        }
        return AgentToolResult("\(clicks.count) clicks, \(typing.count) typing spans, \(scrolls.count) scrolls, \(drags.count) drags, \(switches.count) app switches.",
                               structured: structured)
    }

    // MARK: JSON for agents

    /// `extra` with the range as `range` when it plays, else `cut_at`.
    func placed(_ range: TimeRange, _ extra: JSONValue = [:]) -> JSONValue {
        let time = editedTime
        if let edited = time.edited(range) { return extra.setting("range", to: edited) }
        return extra.setting("cut_at", to: .number(time.edited(range.start).rounded3))
    }

    func zoomJSON(_ zoom: ZoomSegment) -> JSONValue {
        placed(zoom.range, [
            "id": .string(zoom.id.uuidString),
            "mode": .string(zoom.mode == .follow ? "auto" : "manual"),
            "scale": .number(zoom.scale.rounded3),
            "center": ["x": .number(Double(zoom.center.x).rounded3), "y": .number(Double(zoom.center.y).rounded3)],
            "instant": .bool(zoom.isInstant),
            "enabled": .bool(zoom.isEnabled),
            "automatic": .bool(zoom.isAutomatic),
        ])
    }

    func cameraJSON(_ camera: CameraOverlay) -> JSONValue {
        let shape = switch camera.shape {
        case .circle: "circle"
        case .square: "square"
        case .roundedRectangle: "rectangle"
        }
        return [
            "visible": .bool(camera.isVisible),
            "shape": .string(shape),
            "size": .number(camera.size.rounded3),
            "position": ["x": .number(Double(camera.center.x).rounded3), "y": .number(Double(camera.center.y).rounded3)],
            "roundness": .number(camera.roundness.rounded3),
            "mirrored": .bool(camera.isMirrored),
            "background": [
                "effect": .string(camera.background.effect.rawValue),
                "strength": .number(camera.background.blurAmount.rounded3),
                "color": .string(Self.hex(camera.background.color)),
            ],
        ]
    }

    func cameraLayoutJSON(_ segment: CameraLayoutSegment) -> JSONValue {
        placed(segment.range, [
            "id": .string(segment.id.uuidString),
            "layout": .string(segment.layout == .fullFrame ? "camera_only" : "screen_only"),
        ])
    }

    func backgroundJSON(_ background: VideoBackground) -> JSONValue {
        let fill: JSONValue = switch background.fill {
        case .none: ["kind": "none"]
        case let .solid(color): ["kind": "color", "color": .string(Self.hex(color))]
        case let .gradient(preset): ["kind": "gradient", "gradient": .string(preset.rawValue)]
        case .customGradient: ["kind": "custom_gradient"]
        case .image: ["kind": "image"]
        case .video: ["kind": "video"]
        }
        return [
            "fill": fill,
            "padding": .number(background.padding.rounded3),
            "corner_radius": .number(background.cornerRadius.rounded3),
            "shadow": .bool(background.shadow),
            "aspect": .string(background.aspect.rawValue),
        ]
    }

    func audioJSON() -> JSONValue {
        func track(_ role: AudioRole) -> JSONValue {
            guard audioTracks.contains(where: { $0.role == role }) else { return .null }
            let volume = project.trackVolumes[role]
            return ["volume": .number(volume.volume.rounded3), "muted": .bool(volume.isMuted)]
        }
        let voice = project.voice ?? VoiceProcessing()
        return [
            "system": track(.system),
            "microphone": track(.microphone),
            "voice_cleanup": ["noise": .string(voice.noiseReduction.rawValue), "normalize": .bool(voice.normalizes)],
        ]
    }

    func suggestionsJSON(_ layer: AutoEditLayer) -> JSONValue {
        let pausesOn = layer.groups.contains(.pauses)
        let pauses: [JSONValue] = layer.pauses.map { item in
            let cut = pausesOn ? item.cut(pacing: layer.pacing) : nil
            return placed(cut ?? item.pause.range, [
                "id": .string("pause-\(item.id)"),
                "kind": "pauses",
                "pause": .string(item.pause.kind.rawValue),
                "applied": .bool(cut != nil),
                "seconds": .number((cut ?? item.pause.range).duration.rounded3),
            ])
        }
        let removals: [JSONValue] = layer.removals.map { removal in
            placed(removal.range, [
                "id": .string(removal.id.uuidString),
                "kind": .string(removal.group.rawValue),
                "text": .string(removal.text),
                "applied": .bool(removal.isEnabled && layer.groups.contains(removal.group)),
            ])
        }
        return [
            "judged_by": .string(layer.judgedBy),
            "pacing": .string(layer.pacing.rawValue),
            "kinds_on": .array(AutoEditGroup.allCases.filter(layer.groups.contains).map { .string($0.rawValue) }),
            "removed_seconds": .number(layer.removedDuration.rounded3),
            "pauses": .array(pauses),
            "removals": .array(removals),
        ]
    }

    func captionsJSON(_ captions: CaptionSettings) -> JSONValue {
        [
            "enabled": .bool(captions.isEnabled),
            "style": .string(captions.style.rawValue),
            "position": .string(captions.position.rawValue),
            "size": .string(captions.size.rawValue),
        ]
    }

    func mediaJSON(_ item: MediaItem) -> JSONValue {
        var json: JSONValue = [
            "id": .string(item.id.uuidString),
            "name": .string(item.name),
            "kind": .string(item.wasGIF ? "gif" : item.kind.rawValue),
            "width": .number(item.size.width),
            "height": .number(item.size.height),
            "has_sound": .bool(item.hasAudio),
        ]
        if item.isMovie { json = json.setting("duration", to: .number(item.duration.rounded3)) }
        return json
    }

    func clipJSON(_ clip: MediaClip) -> JSONValue {
        let role = switch clip.role {
        case .screen: "screen"
        case .fullFrame: "full_frame"
        case .camera: "camera"
        }
        var json = placed(clip.range, [
            "id": .string(clip.id.uuidString),
            "media_id": .string(clip.mediaID.uuidString),
            "role": .string(role),
            "fit": .string(clip.fit.rawValue),
            "crossfade": .number(clip.crossfade.rounded3),
            "sound": .string(clip.sound == .muted ? "muted" : "replaces_microphone"),
            "push_in": .bool(clip.pushIn),
            "clip_start": .number(clip.offset.rounded3),
        ])
        if clip.role == .camera { json = json.setting("camera_scope", to: .string(clip.cameraScope == .always ? "everywhere" : "camera_only")) }
        if let confidence = clip.syncConfidence { json = json.setting("sync_confidence", to: .number(confidence.rounded3)) }
        return json
    }

    static func hex(_ color: RGBAColor) -> String {
        func byte(_ value: Double) -> Int { Int((value.clamped(to: 0...1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(color.red), byte(color.green), byte(color.blue))
    }
}
