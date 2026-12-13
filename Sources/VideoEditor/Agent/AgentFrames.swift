import AgentTools
import AppCore
import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Pictures for agents (AG-2): one moment of the edit, the screen or the
/// camera alone, and contact sheets. Frames render off the main actor from
/// the same composition the export uses, so they show what the video will.
extension VideoEditorModel {
    func frameResult(at time: Double, layer: String, width: Int) async throws -> AgentToolResult {
        guard let media else { throw AgentError(.failed, "The recording isn't loaded.") }
        let editedTime = editedTime
        _ = try editedTime.source(time, field: "time")
        let image: CGImage
        switch layer {
        case "camera":
            image = try await cameraFrame(atSource: editedTime.source(time, field: "time"), width: width)
        default:
            var shown = agentFrameProject()
            var zoomEnabled = true
            if layer == "screen" {
                shown.camera = nil
                shown.clips = []
                shown.background = VideoBackground()
                shown.captions = nil
                zoomEnabled = false
            }
            let images = try await Self.renderFrames(source: media, project: shown, zoomEnabled: zoomEnabled, zoomPaths: zoomPaths,
                                                     times: [time], width: width)
            guard let first = images.first ?? nil else { throw AgentError(.failed, "The frame at \(time.agentText) s couldn't be drawn.") }
            image = first
        }
        let png = try Self.png(image)
        return AgentToolResult("The \(layer) at \(time.agentText) s (\(image.width) × \(image.height)).", structured: [
            "time": .number(time.rounded3), "layer": .string(layer),
            "width": .number(Double(image.width)), "height": .number(Double(image.height)),
        ], images: [AgentImage(png: png)])
    }

    func contactSheetResult(range: (start: Double, end: Double)?, count: Int, width: Int) async throws -> AgentToolResult {
        guard let media else { throw AgentError(.failed, "The recording isn't loaded.") }
        let total = editedTime.duration
        let span = range ?? (0, total)
        guard span.start < total else {
            throw AgentError(.outOfRange, "range.start: \(span.start.agentText) s is past the end of the edited video (\(total.agentText) s).")
        }
        let end = min(span.end, total)
        let step = (end - span.start) / Double(count)
        let times = (0..<count).map { span.start + (Double($0) + 0.5) * step }
        let columns = count <= 4 ? count : count <= 9 ? 3 : count <= 16 ? 4 : count <= 25 ? 5 : 6
        let gap = 8
        let tileWidth = max(64, (width - gap * (columns + 1)) / columns)
        let frames = try await Self.renderFrames(source: media, project: agentFrameProject(), zoomEnabled: true, zoomPaths: zoomPaths,
                                                 times: times, width: tileWidth)
        guard let sheet = Self.contactSheet(frames: zip(times, frames).map { ($0, $1) }, columns: columns, tileWidth: tileWidth, gap: gap) else {
            throw AgentError(.failed, "The contact sheet couldn't be drawn.")
        }
        return AgentToolResult("\(count) frames from \(span.start.agentText) s to \(end.agentText) s, each labeled with its time.", structured: [
            "times": .array(times.map { .number($0.rounded3) }),
            "width": .number(Double(sheet.width)), "height": .number(Double(sheet.height)),
        ], images: [AgentImage(png: try Self.png(sheet))])
    }

    /// The project as frames show it: the voice doesn't matter to a
    /// picture, so it's left out rather than processed.
    private func agentFrameProject() -> VideoEditProject {
        var shown = project
        shown.voice = nil
        return shown
    }

    /// The camera alone at source `time`: an imported camera clip showing
    /// then, else the recorded webcam.
    private func cameraFrame(atSource time: Double, width: Int) async throws -> CGImage {
        if let clip = project.clips(in: .camera).first(where: { $0.range.contains(time) }), let item = project.mediaItem(clip.mediaID) {
            let image = item.isMovie
                ? try await Self.movieFrame(url: item.url, trackID: nil, at: clip.mediaTime(atSource: time), width: width)
                : Self.picture(url: item.url, width: width)
            guard let image else { throw AgentError(.failed, "The camera clip's frame couldn't be read.") }
            return image
        }
        guard let media, let camera = media.camera else {
            throw AgentError(.notFound, "There's no camera at that moment: the recording has no webcam and no camera clip there.")
        }
        guard let image = try await Self.movieFrame(url: media.url, trackID: camera.trackID, at: max(time, camera.firstFrameTime), width: width) else {
            throw AgentError(.failed, "The camera frame couldn't be read.")
        }
        return image
    }

    // MARK: Rendering (off the main actor)

    /// Frames of `project`'s edit at edited `times`, `width` pixels wide;
    /// `nil` for a frame that couldn't be drawn.
    nonisolated static func renderFrames(source: SourceMedia, project: VideoEditProject, zoomEnabled: Bool, zoomPaths: ZoomPaths,
                                         times: [Double], width: Int) async throws -> [CGImage?] {
        let edit: EditComposition
        do {
            edit = try await CompositionBuilder.build(
                source: source, project: project,
                options: .init(shortSideCap: 1440, frameRate: 30, zoomEnabled: zoomEnabled, zoomPaths: zoomPaths)
            )
        } catch {
            throw AgentError(.failed, "The edit couldn't be drawn: \(error.localizedDescription)")
        }
        let generator = AVAssetImageGenerator(asset: edit.composition)
        generator.videoComposition = edit.videoComposition
        generator.appliesPreferredTrackTransform = true
        let renderSize = edit.videoComposition?.renderSize ?? source.size
        let height = renderSize.width > 0 ? (Double(width) * renderSize.height / renderSize.width).rounded() : Double(width)
        generator.maximumSize = CGSize(width: Double(width), height: height)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // The last moment is the end of the last frame, which has no image.
        let last = max(0, edit.timeline.outputDuration - 1.0 / 60)
        var images: [CGImage?] = []
        for time in times {
            let image = try? await generator.image(at: CompositionBuilder.cmTime(min(time, last))).image
            images.append(image)
        }
        return images
    }

    /// One video track's frame (`nil` track: the movie's first video track).
    nonisolated static func movieFrame(url: URL, trackID: CMPersistentTrackID?, at time: Double, width: Int) async throws -> CGImage? {
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = trackID.flatMap({ id in videoTracks.first { $0.trackID == id } }) ?? videoTracks.first else { return nil }
        let (timeRange, transform) = try await track.load(.timeRange, .preferredTransform)
        // Only this track: a movie with a screen and a webcam would draw both.
        let composition = AVMutableComposition()
        guard let copy = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return nil }
        try copy.insertTimeRange(timeRange, of: track, at: timeRange.start)
        copy.preferredTransform = transform
        let generator = AVAssetImageGenerator(asset: composition)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: Double(width), height: Double(width) * 4)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1.0 / 30, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = .zero
        let end = timeRange.end.seconds - 1.0 / 30
        let at = min(max(time, timeRange.start.seconds), max(timeRange.start.seconds, end))
        return try? await generator.image(at: CMTime(seconds: at, preferredTimescale: 600)).image
    }

    nonisolated static func picture(url: URL, width: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: width,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// A grid of `frames`, each with its time in the corner. Frames that
    /// couldn't be drawn stay gray.
    nonisolated static func contactSheet(frames: [(time: Double, image: CGImage?)], columns: Int, tileWidth: Int, gap: Int) -> CGImage? {
        guard !frames.isEmpty else { return nil }
        let sample = frames.lazy.compactMap(\.image).first
        let aspect = sample.map { Double($0.height) / Double(max(1, $0.width)) } ?? 9.0 / 16
        let tileHeight = Int((Double(tileWidth) * aspect).rounded())
        let rows = (frames.count + columns - 1) / columns
        let width = gap + columns * (tileWidth + gap)
        let height = gap + rows * (tileHeight + gap)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // Content, not chrome: a fixed dark sheet reads the same in any theme.
        context.setFillColor(CGColor(gray: 0.12, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, max(11, CGFloat(tileWidth) / 18), nil)
        for (index, frame) in frames.enumerated() {
            let column = index % columns, row = index / columns
            // Core Graphics counts rows from the bottom.
            let tile = CGRect(x: gap + column * (tileWidth + gap), y: height - (row + 1) * (tileHeight + gap),
                              width: tileWidth, height: tileHeight)
            if let image = frame.image {
                context.draw(image, in: tile)
            } else {
                context.setFillColor(CGColor(gray: 0.3, alpha: 1))
                context.fill(tile)
            }
            let label = NSAttributedString(string: frame.time.agentText + " s", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(label)
            // Typographic bounds: image bounds would include where the last label left the pen.
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
            let padding = 4.0
            let box = CGRect(x: tile.minX + padding, y: tile.minY + padding,
                             width: textWidth + padding * 2, height: ascent + descent + padding)
            context.setFillColor(CGColor(gray: 0, alpha: 0.6))
            context.addPath(CGPath(roundedRect: box, cornerWidth: 4, cornerHeight: 4, transform: nil))
            context.fillPath()
            context.textPosition = CGPoint(x: box.minX + padding, y: box.minY + padding / 2 + descent)
            CTLineDraw(line, context)
        }
        return context.makeImage()
    }

    nonisolated static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw AgentError(.failed, "The picture couldn't be encoded.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw AgentError(.failed, "The picture couldn't be encoded.") }
        return data as Data
    }
}
