import AppCore
import AppKit
import AutoEdit
import Foundation

/// Imported media (PRD §5.14): importing, placing and editing clips, and
/// Sync to Recording.
extension VideoEditorModel {
    var selectedClip: MediaClip? { selectedClipID.flatMap { project.clip($0) } }
    var selectedClipItem: MediaItem? { selectedClip.flatMap { project.mediaItem($0.mediaID) } }

    /// One frame of the recording, for nudges (MD-5).
    var frameDuration: Double { 1 / max(1, media?.frameRate ?? 30) }

    // MARK: Import (MD-1)

    /// Import Media… (⌘I): copies the chosen files in and shows them in the
    /// Media pane, ready to place.
    func showImportPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = MediaLibrary.contentTypes
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose movies, pictures or GIFs to use in this recording"
        panel.prompt = "Import"
        guard panel.runModal() == .OK else { return }
        inspectorSection = .media
        importMedia(panel.urls)
    }

    /// Copies `urls` in. With `time`, also places them there one after
    /// another as `role` clips (a drop on the timeline or the preview).
    func importMedia(_ urls: [URL], placeAt time: Double? = nil, role: MediaClip.Role = .screen) {
        let urls = urls.filter(MediaLibrary.canImport)
        guard !urls.isEmpty else {
            NSSound.beep()
            return
        }
        importingMediaCount += urls.count
        Task { [weak self] in
            var cursor = time
            for url in urls {
                let result = await Task.detached(priority: .userInitiated) { () -> Result<MediaItem, any Error> in
                    do { return .success(try await MediaLibrary.importFile(url)) } catch { return .failure(error) }
                }.value
                guard let self else { return }
                importingMediaCount -= 1
                switch result {
                case let .success(item):
                    var placed: MediaClip?
                    edit { project in
                        project.addMedia(item)
                        if let at = cursor { placed = project.addClip(item, at: at, role: role) }
                    }
                    if let placed {
                        cursor = placed.range.end
                        selectClip(placed.id)
                    }
                case let .failure(error):
                    mediaImportError = error.localizedDescription
                    Log.editor.error("Media import failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    /// Removes an imported item and its clips from the project. The copy
    /// stays on disk, so undo brings it back.
    func removeMedia(_ id: MediaItem.ID) {
        edit { $0.removeMedia(id: id) }
    }

    /// Loads the imported movies' tracks, then rebuilds the preview.
    func loadClipMedia() {
        clipMediaTask?.cancel()
        let project = project
        clipMediaTask = Task { [weak self] in
            let media = await ClipMedia.load(for: project)
            guard !Task.isCancelled, let self else { return }
            clipMedia = media
            rebuildPlayerItem(seekToSource: playhead)
        }
    }

    // MARK: Clips (MD-2–MD-4, MD-6, MD-8)

    /// Places `item` at the playhead as a `role` clip and selects it.
    func addClipAtPlayhead(_ item: MediaItem, role: MediaClip.Role) {
        var added: MediaClip?
        edit { added = $0.addClip(item, at: playhead, role: role) }
        if let added { selectClip(added.id) } else { NSSound.beep() }
    }

    func selectClip(_ id: MediaClip.ID) {
        selectedClipID = id
        inspectorSection = .media
    }

    /// Changes the selected clip's settings; beeps when the change doesn't
    /// fit (a role that moves it onto a lane where it would overlap).
    func updateSelectedClip(_ change: (inout MediaClip) -> Void) {
        guard var clip = selectedClip else { return }
        change(&clip)
        var fitted = true
        edit(coalescingKey: "clip.\(clip.id)") { fitted = $0.updateClip(clip) }
        if !fitted { NSSound.beep() }
    }

    /// ⌥← / ⌥→: the selected clip's content a frame earlier or later (MD-5).
    func nudgeSelectedClip(frames: Int) {
        guard let id = selectedClipID else { return }
        let frameDuration = frameDuration
        edit(coalescingKey: "clip.nudge.\(id)") { $0.nudgeClip(id: id, frames: frames, frameDuration: frameDuration) }
    }

    /// Splits the selected clip at the playhead; returns whether it did.
    @discardableResult
    func splitSelectedClipAtPlayhead() -> Bool {
        guard let clip = selectedClip, clip.range.contains(playhead) else { return false }
        var second: MediaClip?
        edit { second = $0.splitClip(id: clip.id, at: playhead) }
        if let second { selectedClipID = second.id }
        return second != nil
    }

    /// Makes the selected clip as long as its movie and lane allow (MD-4).
    func extendSelectedClip() {
        guard let id = selectedClipID else { return }
        edit { $0.extendClip(id: id) }
    }

    // MARK: Sync to Recording (MD-5)

    /// The selected clip is a movie with sound and the recording has a
    /// microphone to match it against.
    var canSyncSelectedClip: Bool {
        guard let item = selectedClipItem, item.isMovie, item.hasAudio else { return false }
        return media?.audioTracks.contains { $0.role == .microphone } == true && syncingClipID == nil
    }

    /// Lines the selected clip up with the recording by their sound, then
    /// says how sure the match is.
    func syncSelectedClip() {
        guard canSyncSelectedClip, let id = selectedClipID else { return }
        syncingClipID = id
        syncMessage = nil
        syncTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await syncClip(id)
            guard !Task.isCancelled else { return }
            syncingClipID = nil
            syncTask = nil
            // Shown with the clip it's about; another clip may be selected by now.
            if selectedClipID == id { syncMessage = outcome.message }
        }
    }

    /// What Sync to Recording did, in words, and whether it moved the clip.
    struct SyncOutcome {
        var message: String
        var match: SoundSync.Match?
        var applied = false
    }

    /// Matches a clip's sound with the microphone track and lines the clip
    /// up (MD-5, ADR-51), as one undo step (named `actionName`, if given).
    func syncClip(_ id: MediaClip.ID, actionName: String? = nil) async -> SyncOutcome {
        guard let media, let clip = project.clip(id), let item = project.mediaItem(clip.mediaID), item.hasAudio else {
            return SyncOutcome(message: "The clip has no sound to match.")
        }
        let recording = media.url
        let clipURL = item.url
        let frameDuration = frameDuration
        let work = Task.detached(priority: .userInitiated) { () async throws -> (SoundSync.Match?, Double, Double) in
            async let reference = SoundSync.decodeMicrophone(of: recording)
            async let sound = SoundSync.decodeClip(clipURL)
            let (microphone, clipAudio) = try await (reference, sound)
            let match = SoundSync.match(reference: microphone.samples, clip: clipAudio.samples, frameDuration: frameDuration)
            return (match, microphone.startTime, clipAudio.startTime)
        }
        let outcome: Result<(SoundSync.Match?, Double, Double), any Error>
        do {
            outcome = .success(try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() })
        } catch {
            outcome = .failure(error)
        }
        switch outcome {
        case let .success((match?, microphoneStart, clipStart)) where match.isMatched:
            // Deleted while its sound was being matched.
            guard project.clip(id) != nil else { return SyncOutcome(message: "The clip was removed.", match: match) }
            let mediaStart = microphoneStart + match.offset - clipStart / match.rate
            var applied = false
            edit(named: actionName) { applied = $0.applySync(id: id, mediaStart: mediaStart, rate: match.rate, confidence: match.confidence) }
            let drift = abs(match.rate - 1) > 1e-7 ? ", clock drift corrected" : ""
            Log.editor.info("Sync matched: offset \(match.offset)s, confidence \(match.confidence), rate \(match.rate)")
            return SyncOutcome(
                message: applied
                    ? "Synced: \(Self.confidenceText(match.confidence))\(drift)."
                    : "The sound matches, but another clip is where it lines up.",
                match: match, applied: applied
            )
        case let .success((match, _, _)):
            return SyncOutcome(message: "The sound doesn't match the recording. Place the clip by hand; ⌥← and ⌥→ move it a frame.", match: match)
        case let .failure(error):
            Log.editor.error("Sync failed: \(error.localizedDescription, privacy: .public)")
            return SyncOutcome(message: error.localizedDescription)
        }
    }

    /// How sure a match is, in words (the peak ratio, ADR-51).
    static func confidenceText(_ confidence: Double) -> String {
        confidence >= 10 ? "very sure" : confidence >= 5 ? "sure" : "fairly sure"
    }
}
