import AppCore
import AVFoundation
import Foundation
import Sharing
import Transcription

/// Choices for one shared video (Settings ▸ Sharing defaults, PRD SH-4).
public struct SharePackageOptions: Sendable, Hashable {
    /// The largest version to make, by its shorter side (SHARING §4).
    public var highest: Int
    /// Adds `download.mp4` (the "Optimize for Sharing" MP4).
    public var includesDownload: Bool

    public init(highest: Int = 2160, includesDownload: Bool = false) {
        self.highest = highest
        self.includesDownload = includesDownload
    }
}

/// A version's files, ready to upload, and what the site needs to know
/// about them.
public struct SharePackage: Sendable {
    public var folder: URL
    public var manifest: ShareManifest
    /// The largest version at or below 1080p: uploaded first (SHARING §5).
    public var primaryRendition: String
    public var renditions: [HLSRendition]
}

/// Builds the files of a shared video (PRD SH-2, SH-8; SHARING §4):
/// the HLS versions and scrub previews in one render pass, then captions,
/// chapters, transcript and cover, then the optional download.
public enum SharePackageBuilder {
    /// - Parameters:
    ///   - cover: the cover JPEG (`VideoEditorModel.coverImage()`), rendered by the caller.
    ///   - folder: emptied first.
    ///   - progress: 0…1, on any thread.
    public static func build(
        source: SourceMedia,
        project: VideoEditProject,
        zoomPaths: ZoomPaths,
        cover: Data?,
        options: SharePackageOptions,
        into folder: URL,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> SharePackage {
        let signpostID = Log.signposter.makeSignpostID()
        let interval = Log.signposter.beginInterval("sharePackage", id: signpostID)
        defer { Log.signposter.endInterval("sharePackage", interval) }

        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // Small files first: they upload first.
        if let cover { try cover.write(to: folder.appendingPathComponent("cover.jpg")) }
        let timeline = project.timeline
        let placed = project.placedChapters(timeline: timeline)
        if !placed.isEmpty {
            try ChapterFiles.webVTT(placed).write(to: folder.appendingPathComponent("chapters.vtt"), atomically: true, encoding: .utf8)
            try ChapterFiles.json(placed).write(to: folder.appendingPathComponent("chapters.json"))
        }
        var captions: [ShareManifest.Caption] = []
        if let transcript = project.transcript, !transcript.words.isEmpty {
            try transcriptJSON(transcript, timeline: timeline).write(to: folder.appendingPathComponent("transcript.json"))
            // Captions drawn into the picture aren't offered again as a track.
            if project.captions?.isEnabled != true {
                let cues = CaptionBuilder.cues(words: transcript.words, timeline: timeline)
                if !cues.isEmpty {
                    let path = "captions/\(transcript.language.rawValue).vtt"
                    let url = folder.appendingPathComponent(path)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try CaptionBuilder.vtt(cues).write(to: url, atomically: true, encoding: .utf8)
                    captions.append(.init(language: transcript.language.rawValue, label: transcript.language.title, path: path))
                }
            }
        }

        // The versions, in one pass at the top version's size.
        let canvas = RenderPlan(project: project, sourceSize: source.size, orientation: source.orientation).renderSize
        let frameRate = min(ExportFrameRate.original.resolve(sourceFrameRate: source.frameRate), 60)
        let rungs = HLSLadder.rungs(canvas: canvas, frameRate: frameRate, highest: options.highest)
        guard let top = rungs.first else { throw HLSLadderEncoder.Failure.setup("the video is too small to share") }
        let downloadShare = options.includesDownload ? 0.2 : 0
        let edit = try await CompositionBuilder.build(
            source: source, project: project,
            options: .init(shortSide: Double(top.shortSide), frameRate: top.frameRate, zoomPaths: zoomPaths),
            voiceProgress: { progress($0 * 0.05) }
        )
        let renditions = try await HLSLadderEncoder(edit: edit, rungs: rungs, directory: folder, progress: {
            progress(0.05 + $0 * (0.95 - downloadShare))
        }).run()

        if options.includesDownload {
            _ = try await VideoExporter.exportMP4(
                source: source, project: project, settings: ExportSettings(optimizeForSharing: true),
                to: folder.appendingPathComponent("download.mp4"), zoomPaths: zoomPaths
            ) { progress(1 - downloadShare + $0 * downloadShare) }
        }

        let manifest = ShareManifest(
            renditions: renditions.map {
                ShareManifest.Rendition(name: $0.name, width: $0.width, height: $0.height, frameRate: Double($0.frameRate),
                                        bandwidth: $0.bandwidth, averageBandwidth: $0.averageBandwidth, codecs: $0.codecs,
                                        playlist: "\($0.name)/index.m3u8", segments: $0.segmentDurations.count)
            },
            captions: captions,
            chapters: placed.map { SharedChapter(start: $0.start, title: $0.title, description: $0.description) },
            files: try ShareFolder.manifestFiles(in: folder)
        )
        progress(1)
        return SharePackage(folder: folder, manifest: manifest, primaryRendition: primaryRendition(renditions.map { $0.name }),
                            renditions: renditions)
    }

    /// The largest version at or below 1080p, else the smallest.
    public static func primaryRendition(_ names: [String]) -> String {
        let heights = names.compactMap { name in Int(name.dropLast()).map { (name, $0) } }
        return heights.filter { $0.1 <= 1080 }.max { $0.1 < $1.1 }?.0 ?? heights.min { $0.1 < $1.1 }?.0 ?? names.first ?? "1080p"
    }

    /// The Transcript tab's sentences, in edited seconds.
    static func transcriptJSON(_ transcript: Transcript, timeline: Timeline) throws -> Data {
        struct Sentence: Encodable {
            var start: Double
            var end: Double
            var text: String
        }
        struct Body: Encodable {
            var language: String
            var sentences: [Sentence]
        }
        let words = transcript.words
        let sentences = VideoEditorModel.sentences(words, timeline: timeline, includeRemoved: false).map { sentence in
            let start = timeline.nearestOutputTime(forSource: words[sentence.words.lowerBound].start)
            let end = timeline.nearestOutputTime(forSource: words[sentence.words.upperBound].end)
            return Sentence(start: rounded(start), end: rounded(max(start, end)), text: sentence.text)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Body(language: transcript.language.rawValue, sentences: sentences))
    }

    private static func rounded(_ seconds: Double) -> Double { (seconds * 1000).rounded() / 1000 }
}
