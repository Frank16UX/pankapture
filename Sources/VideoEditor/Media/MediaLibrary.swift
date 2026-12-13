import AppCore
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Imports pictures and movies for clips (PRD MD-1, ADR-50): copies them to
/// `<Application Support>/Pankapture/Media/<uuid>.<ext>`, so a project keeps
/// working when the original moves, and turns animated GIFs into movies.
public enum MediaLibrary {
    public static var directory: URL { AppPaths.media }

    public enum ImportError: LocalizedError {
        case unsupported(String)
        case unreadable(String)

        public var errorDescription: String? {
            switch self {
            case let .unsupported(name): "“\(name)” isn't a movie or picture the editor can use."
            case let .unreadable(name): "“\(name)” couldn't be read."
            }
        }
    }

    /// The file types the importer takes: movies, pictures and GIFs.
    public static let contentTypes: [UTType] = [.movie, .image]

    /// Whether `url` looks importable, by file type.
    public static func canImport(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return contentTypes.contains { type.conforms(to: $0) }
    }

    /// Copies `url` into the library and describes it. A GIF with more than
    /// one frame becomes an HEVC-with-alpha movie.
    public static func importFile(_ url: URL) async throws -> MediaItem {
        let signpostID = Log.signposter.makeSignpostID()
        let interval = Log.signposter.beginInterval("importMedia", id: signpostID)
        defer { Log.signposter.endInterval("importMedia", interval) }

        let name = url.lastPathComponent
        guard let type = UTType(filenameExtension: url.pathExtension) else { throw ImportError.unsupported(name) }
        try AppPaths.ensure(directory)
        let id = UUID()

        if type.conforms(to: .gif), let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 1 {
            let copy = directory.appendingPathComponent(id.uuidString).appendingPathExtension("mov")
            do {
                try await withBlockingExecutor(label: "com.franklinperez.Pankapture.media.gif") {
                    try await GIFMovieWriter.write(source, to: copy)
                }
                var item = try await describeMovie(copy, id: id, name: name)
                item.wasGIF = true
                return item
            } catch {
                // A half-written movie would stay in the library forever.
                try? FileManager.default.removeItem(at: copy)
                throw error
            }
        }
        if type.conforms(to: .movie) || type.conforms(to: .video) {
            let copy = try copyIn(url, id: id)
            do {
                return try await describeMovie(copy, id: id, name: name)
            } catch {
                try? FileManager.default.removeItem(at: copy)
                throw error
            }
        }
        if type.conforms(to: .image) {
            let copy = try copyIn(url, id: id)
            guard let size = pictureSize(copy) else {
                try? FileManager.default.removeItem(at: copy)
                throw ImportError.unreadable(name)
            }
            return MediaItem(id: id, kind: .picture, fileName: copy.lastPathComponent, name: name, duration: 0, size: size)
        }
        throw ImportError.unsupported(name)
    }

    private static func copyIn(_ url: URL, id: UUID) throws -> URL {
        let copy = directory.appendingPathComponent(id.uuidString).appendingPathExtension(url.pathExtension.lowercased())
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }

    /// A movie's length, upright size, orientation and whether it has sound.
    static func describeMovie(_ url: URL, id: UUID, name: String) async throws -> MediaItem {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ImportError.unreadable(name) }
        let (naturalSize, transform, range) = try await track.load(.naturalSize, .preferredTransform, .timeRange)
        let orientation = SourceMedia.orientation(for: transform)
        let size: CGSize = switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored: CGSize(width: naturalSize.height, height: naturalSize.width)
        default: naturalSize
        }
        let duration = range.end.seconds
        guard duration.isFinite, duration > 0, size.width > 0, size.height > 0 else { throw ImportError.unreadable(name) }
        let hasAudio = !(try await asset.loadTracks(withMediaType: .audio)).isEmpty
        return MediaItem(id: id, kind: .video, fileName: url.lastPathComponent, name: name, duration: duration,
                         size: size, hasAudio: hasAudio, orientation: orientation)
    }

    /// A picture's upright size, from its properties.
    static func pictureSize(_ url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double, width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32) ?? 1
        return orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }
}

/// Turns an animated GIF into an HEVC-with-alpha movie (ADR-50), so every
/// moving clip plays through the composition and keeps its transparency.
enum GIFMovieWriter {
    /// Browsers treat shorter delays as 0.1 s; so do we.
    static let defaultDelay = 0.1
    /// HEVC needs even sizes, and tiny ones don't encode; small GIFs are
    /// scaled up to this shorter side.
    static let minimumShortSide: CGFloat = 256
    static let maximumLongSide: CGFloat = 2048

    static func write(_ source: CGImageSource, to url: URL) async throws {
        let count = CGImageSourceGetCount(source)
        guard count > 0, let first = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw MediaLibrary.ImportError.unreadable(url.lastPathComponent)
        }
        let size = outputSize(CGSize(width: first.width, height: first.height))
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevcWithAlpha,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        guard writer.canAdd(input) else { throw MediaLibrary.ImportError.unreadable(url.lastPathComponent) }
        writer.add(input)
        guard writer.startWriting() else {
            throw MediaLibrary.ImportError.unreadable(writer.error?.localizedDescription ?? url.lastPathComponent)
        }
        writer.startSession(atSourceTime: .zero)

        var time = 0.0
        for index in 0..<count {
            guard let image = CGImageSourceCreateImageAtIndex(source, index, nil),
                  let pool = adaptor.pixelBufferPool else { continue }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { continue }
            draw(image, into: buffer, size: size)
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            adaptor.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600))
            time += delay(source, at: index)
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: time, preferredTimescale: 600))
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw MediaLibrary.ImportError.unreadable(writer.error?.localizedDescription ?? url.lastPathComponent)
        }
    }

    /// Even width and height, scaled into the encoder's comfortable range.
    static func outputSize(_ size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return CGSize(width: minimumShortSide, height: minimumShortSide) }
        var scale = max(1, minimumShortSide / min(size.width, size.height))
        scale = min(scale, maximumLongSide / max(size.width, size.height))
        func even(_ value: CGFloat) -> CGFloat { max(2, (value / 2).rounded() * 2) }
        return CGSize(width: even(size.width * scale), height: even(size.height * scale))
    }

    /// The frame's delay in seconds.
    static func delay(_ source: CGImageSource, at index: Int) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0
        return delay < 0.011 ? defaultDelay : delay
    }

    private static func draw(_ image: CGImage, into buffer: CVPixelBuffer, size: CGSize) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return }
        context.clear(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(origin: .zero, size: size))
    }
}

/// The movies behind a project's clips, loaded for composition builds. Not
/// `Sendable` (`AVAssetTrack` isn't); load it where it's used.
public struct ClipMedia {
    public struct Movie {
        /// Held so the tracks stay usable: a track only holds its asset weakly.
        public let asset: AVURLAsset
        public let video: AVAssetTrack
        public let audio: AVAssetTrack?
        /// Media seconds with pictures.
        public let videoRange: TimeRange
        /// Media seconds with sound.
        public let audioRange: TimeRange?
    }

    public var movies: [MediaItem.ID: Movie]
    /// Every movie a load tried, including any that couldn't be read, so an
    /// unreadable file doesn't make every edit load the movies again.
    public var attempted: Set<MediaItem.ID>

    public init(movies: [MediaItem.ID: Movie] = [:], attempted: Set<MediaItem.ID>? = nil) {
        self.movies = movies
        self.attempted = attempted ?? Set(movies.keys)
    }

    /// Whether this was loaded for exactly `project`'s movies.
    public func matches(_ project: VideoEditProject) -> Bool {
        attempted == Set(project.media.filter(\.isMovie).map(\.id))
    }

    /// The project's imported movies. One that can't be read is left out,
    /// and its clips don't show.
    public static func load(for project: VideoEditProject) async -> sending ClipMedia {
        await load(movies: Dictionary(uniqueKeysWithValues: project.media.filter(\.isMovie).map { ($0.id, $0.url) }))
    }

    /// The movies at `movies`' files, by media id.
    static func load(movies urls: [MediaItem.ID: URL]) async -> sending ClipMedia {
        var movies: [MediaItem.ID: Movie] = [:]
        for (id, url) in urls {
            do {
                movies[id] = try await load(url)
            } catch {
                Log.editor.error("Imported movie unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
        return ClipMedia(movies: movies, attempted: Set(urls.keys))
    }

    private static func load(_ url: URL) async throws -> sending Movie {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let video = try await asset.loadTracks(withMediaType: .video).first else { throw VideoEditorError.noVideoTrack }
        let videoRange = try await video.load(.timeRange)
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        var audioRange: TimeRange?
        if let audio {
            let range = try await audio.load(.timeRange)
            audioRange = TimeRange(start: range.start.seconds, end: range.end.seconds)
        }
        return Movie(
            asset: asset, video: video, audio: audio,
            videoRange: TimeRange(start: videoRange.start.seconds, end: videoRange.end.seconds),
            audioRange: audioRange
        )
    }
}
