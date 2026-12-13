import AgentTools
import AppCore
import AppKit
import AutoEdit
import Foundation
import UniformTypeIdentifiers

/// The cover (PRD CH-4, ADR-53): a frame of the edited video under the
/// title, date and duration.
extension VideoEditorModel {
    /// The cover's frame, edited seconds: the person's choice; else the
    /// middle of the first stretch where the camera fills the frame; else a
    /// moment a third into the first chapter (or the video).
    var coverTime: Double {
        let timeline = timeline
        let duration = timeline.outputDuration
        if let chosen = project.metadata?.coverTime { return timeline.nearestOutputTime(forSource: chosen) }
        if media?.camera != nil || project.hasCameraClips,
           let full = project.cameraLayouts.first(where: { $0.layout == .fullFrame && timeline.outputDuration(ofSource: $0.range) > 0.5 }) {
            return timeline.nearestOutputTime(forSource: (full.range.start + full.range.end) / 2)
        }
        let firstEnd = placedChapters.first?.end ?? duration
        return min(max(0, duration - 0.05), max(min(1, duration / 2), firstEnd / 3))
    }

    var isCoverTimeChosen: Bool { project.metadata?.coverTime != nil }

    /// When the recording was made: its file's creation date.
    var recordingDate: Date {
        (try? sourceURL.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .now
    }

    /// The cover at `size` (1920 × 1080 by default).
    func coverImage(size: CGSize = CoverRenderer.size) async throws -> CGImage {
        guard let media else { throw AgentError(.failed, "The recording isn't loaded.") }
        var shown = project
        shown.voice = nil
        let frames = try await Self.renderFrames(source: media, project: shown, zoomEnabled: true, zoomPaths: zoomPaths,
                                                 times: [coverTime], width: Int(size.width))
        guard let cover = CoverRenderer.render(frame: frames.first ?? nil, title: project.metadata?.title ?? "",
                                               date: recordingDate, duration: timeline.outputDuration, size: size)
        else { throw AgentError(.failed, "The cover couldn't be drawn.") }
        return cover
    }

    /// Makes the playhead's frame the cover.
    func useFrameAsCover() {
        let source = timeline.sourceTime(forOutput: timeline.nearestOutputTime(forSource: playhead))
        edit { project in
            var metadata = project.metadata ?? VideoMetadata()
            metadata.coverTime = source
            project.metadata = metadata
        }
    }

    /// Goes back to the suggested frame.
    func useSuggestedCover() {
        edit { $0.metadata?.coverTime = nil }
    }

    /// Saves the cover as a JPEG where the person picks.
    func saveCoverAs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.jpeg]
        let title = project.metadata?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        panel.nameFieldStringValue = (title.isEmpty ? sourceURL.deletingPathExtension().lastPathComponent : title) + " Cover.jpg"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let cover = try await coverImage()
                guard let data = CoverRenderer.jpeg(cover) else { throw AgentError(.failed, "The cover couldn't be encoded.") }
                try data.write(to: url, options: .atomic)
            } catch {
                Log.editor.error("Couldn't save the cover: \((error as? AgentError)?.message ?? error.localizedDescription, privacy: .public)")
                NSSound.beep()
            }
        }
    }

    // MARK: Agent (AG-4)

    func agentSetCover(_ tool: AgentTool, _ a: AgentArguments) async throws -> AgentToolResult {
        let source = try a.number("time").map { try editedTime.source($0, field: "time") }
        let title = a.string("title").map { ChapterPass.clipped($0, to: ChapterPass.titleLimit) }
        if source != nil || title != nil {
            try agentEdit(tool) { project in
                var metadata = project.metadata ?? VideoMetadata()
                if let source { metadata.coverTime = source }
                if let title { metadata.title = title }
                project.metadata = metadata
            }
        }
        let cover = try await coverImage(size: CGSize(width: 1280, height: 720))
        guard let jpeg = CoverRenderer.jpeg(cover, quality: 0.8) else { throw AgentError(.failed, "The cover couldn't be encoded.") }
        let time = coverTime
        return AgentToolResult("The cover uses the frame at \(time.agentText) s\(isCoverTimeChosen ? "" : " (suggested)").", structured: [
            "time": .number(time.rounded3), "chosen": .bool(isCoverTimeChosen), "title": .string(project.metadata?.title ?? ""),
        ], images: [AgentImage(data: jpeg, mimeType: "image/jpeg")])
    }
}
