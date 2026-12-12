import AppCore
import AppKit
import Foundation
import Sharing

/// Publish to Site from the Export sheet (PRD SH-2 to SH-5): the edit as it is now
/// becomes a new version of the recording's video on the owner's site.
extension VideoEditorModel {
    var shareCenter: ShareCenter { .shared }
    var shareRecord: ShareRecord? { shareCenter.record(for: sourceURL) }
    var shareJob: ShareCenter.Job? { shareCenter.job(for: sourceURL) }
    var isSharing: Bool { shareJob?.phase.isRunning == true }

    /// The sheet's starting point: the video's title and summary, and who
    /// can watch as last shared (or the defaults).
    func shareSettingsDraft() -> ShareSettings {
        let title = project.metadata?.title.nilIfBlank ?? shareRecord?.title ?? sourceURL.deletingPathExtension().lastPathComponent
        var settings = ShareSettings(title: title, summary: project.metadata?.summary ?? "", defaults: shareCenter.defaults)
        if let record = shareRecord {
            settings.access = record.access
            settings.expiresAt = record.expiresAt
            settings.allowDownload = record.allowDownload
            settings.allowComments = record.allowComments
        }
        return settings
    }

    /// Starts sharing; the link is copied as soon as the site knows the video.
    func shareOnline(_ settings: ShareSettings, onLink: (@MainActor (URL) -> Void)? = nil) {
        guard let media, !isSharing else { return }
        pause()
        let project = project
        let zoomPaths = zoomPaths
        let size = RenderPlan(project: project, sourceSize: media.size, orientation: media.orientation).renderSize
        let duration = timeline.outputDuration
        Task { [weak self] in
            guard let self else { return }
            // The cover comes from the editor's own renderer, before the pass.
            let cover = (try? await self.coverImage()).flatMap { CoverRenderer.jpeg($0) }
            self.shareCenter.share(recording: self.sourceURL, settings: settings, duration: duration,
                                   width: Int(size.width), height: Int(size.height), onLink: { url in
                Self.copyLink(url)
                onLink?(url)
            }) { folder, progress in
                let package = try await SharePackageBuilder.build(
                    source: media, project: project, zoomPaths: zoomPaths, cover: cover,
                    options: SharePackageOptions(highest: settings.highest, includesDownload: settings.allowDownload),
                    into: folder, progress: progress
                )
                let top = package.renditions.first
                return ShareCenter.PackageResult(manifest: package.manifest, primaryRendition: package.primaryRendition,
                                                 duration: duration, width: top?.width ?? Int(size.width), height: top?.height ?? Int(size.height))
            }
        }
    }

    /// Puts the playhead at `time` (edited seconds), now or once loaded.
    func showMoment(_ time: Double) {
        if media == nil {
            pendingMoment = time
        } else {
            seek(toSource: timeline.sourceTime(forOutput: time))
        }
    }

    func cancelSharing() { shareCenter.cancel(recording: sourceURL) }
    func dismissShareStatus() { shareCenter.dismissJob(recording: sourceURL) }

    func copyShareLink() {
        guard let url = shareRecord?.url else { return }
        Self.copyLink(url)
    }

    func openShareLink() {
        guard let url = shareRecord?.url else { return }
        NSWorkspace.shared.open(url)
    }

    static func copyLink(_ url: URL) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }
}

private extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
