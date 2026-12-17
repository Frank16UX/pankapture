import AppCore
import AVFoundation
import CoreGraphics
import ImageIO

/// One audio track of the source and what it carries.
public struct AudioTrackInfo: Sendable, Identifiable, Equatable {
    public let trackID: CMPersistentTrackID
    public let role: AudioRole
    /// "System Audio", "Microphone", or "Audio 1/2" when the file doesn't say.
    public let label: String
    public let timeRange: TimeRange

    public var id: CMPersistentTrackID { trackID }
}

/// The recorder's webcam track (ADR-25): drawn as a movable layer.
public struct CameraTrackInfo: Sendable, Equatable {
    public let trackID: CMPersistentTrackID
    /// Upright frame size, pixels.
    public let size: CGSize
    public let orientation: CGImagePropertyOrientation
    public let timeRange: TimeRange
    /// Where the first frame is. Recordings made before CAM-7 start the
    /// camera a moment after the screen (an empty edit before it); the
    /// editor shows this frame from the start instead of nothing.
    public let firstFrameTime: Double
    /// How the track's time relates to the recording's: the same, unless
    /// the webcam drifted (recordings made before CAM-8).
    public let clock: CameraClock

    public init(trackID: CMPersistentTrackID, size: CGSize, orientation: CGImagePropertyOrientation,
                timeRange: TimeRange, firstFrameTime: Double? = nil, clock: CameraClock = .inStep) {
        self.trackID = trackID
        self.size = size
        self.orientation = orientation
        self.timeRange = timeRange
        self.firstFrameTime = firstFrameTime ?? timeRange.start
        self.clock = clock
    }
}

/// Where a recording's camera track is, for a time in the recording (CAM-8).
///
/// Some webcams start making up their frame times partway through a
/// recording (exactly one frame interval apart) while really delivering a
/// little slower. Recordings made before CAM-8 kept those times, so from
/// then on the camera falls behind: it ends early, and its lips run ahead
/// of the voice by seconds. The camera keeps time until `driftStart`, then
/// runs at `scale` camera seconds per recording second.
public struct CameraClock: Sendable, Equatable {
    public var driftStart: Double
    public var scale: Double

    public init(driftStart: Double, scale: Double) {
        self.driftStart = driftStart
        self.scale = scale
    }

    public static let inStep = CameraClock(driftStart: 0, scale: 1)

    public var isInStep: Bool { abs(scale - 1) < 1e-9 }

    public func cameraTime(at recordingTime: Double) -> Double {
        recordingTime <= driftStart ? recordingTime : driftStart + (recordingTime - driftStart) * scale
    }

    public func recordingTime(at cameraTime: Double) -> Double {
        cameraTime <= driftStart || scale <= 0 ? cameraTime : driftStart + (cameraTime - driftStart) / scale
    }

    /// A camera track that starts with the screen but ends before it drifted.
    /// A gap under `minimumGap` is the usual stop latency; one over 1% of the
    /// length isn't drift (the camera stopped). `regularSince`: where the
    /// track's frame times became exactly regular, i.e. made up; the drift
    /// is spread over the rest. Without it, over the whole recording.
    static func detect(cameraEnd: Double, firstFrameTime: Double, screenEnd: Double, regularSince: Double? = nil) -> CameraClock {
        let gap = screenEnd - cameraEnd
        guard cameraEnd > 0, firstFrameTime < 0.5, gap > minimumGap, gap < screenEnd * 0.01 else { return .inStep }
        if let start = regularSince, start > 0, cameraEnd - start >= minimumRegularRun {
            return CameraClock(driftStart: start, scale: (cameraEnd - start) / (screenEnd - start))
        }
        return CameraClock(driftStart: 0, scale: cameraEnd / screenEnd)
    }

    static let minimumGap = 0.25
    /// Shorter runs of regular frame times happen by chance.
    static let minimumRegularRun = 60.0

    /// Where the frame times (`sorted`, presentation order) start running
    /// exactly regular to the end: every interval a whole number of the most
    /// common recent one. `nil` if they never do.
    static func regularSince(_ sorted: [CMTime]) -> CMTime? {
        guard sorted.count > 2 else { return nil }
        let tail = sorted.suffix(300)
        let counts = Dictionary(zip(tail, tail.dropFirst()).map { ($1 - $0, 1) }, uniquingKeysWith: +)
        guard let base = counts.filter({ $0.key > .zero }).max(by: { $0.value < $1.value })?.key, base.value > 0 else { return nil }
        var index = sorted.count - 1
        while index > 1 {
            let interval = sorted[index] - sorted[index - 1]
            guard interval.timescale == base.timescale, interval.value > 0, interval.value % base.value == 0 else { break }
            index -= 1
        }
        return sorted[index]
    }
}

/// The source's tracks, resolved for one composition build. Not `Sendable`
/// (`AVAssetTrack` isn't); load it in the isolation domain that uses it.
public struct LoadedTracks {
    public let video: AVAssetTrack
    public let audio: [CMPersistentTrackID: AVAssetTrack]
    public var camera: AVAssetTrack?
    /// The cleaned-up microphone (PRD AU-1), used instead of the recorded
    /// one when the project asks for it.
    public var processedVoice: ProcessedVoice?

    public init(video: AVAssetTrack, audio: [CMPersistentTrackID: AVAssetTrack], camera: AVAssetTrack? = nil) {
        self.video = video
        self.audio = audio
        self.camera = camera
    }

}

/// A processed voice file, loaded for a composition.
public struct ProcessedVoice {
    /// Held so `track` stays usable: a track only holds its asset weakly.
    public let asset: AVURLAsset
    public let track: AVAssetTrack
    /// Where the file's first sample sits on the recording's timeline.
    public let startTime: Double

    public static func load(_ output: VoiceProcessor.Output) async throws -> ProcessedVoice {
        let asset = AVURLAsset(url: output.url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw VoiceProcessor.Failure.renderFailed("the processed voice has no audio")
        }
        return ProcessedVoice(asset: asset, track: track, startTime: output.startTime)
    }
}

/// The loaded properties of a source movie, gathered once with the async
/// AVFoundation loaders. `Sendable` (it holds the asset and track IDs, not
/// `AVAssetTrack`s), so exports can take it off the main actor.
public struct SourceMedia: Sendable {
    public let url: URL
    public let asset: AVURLAsset
    /// Editable duration: the asset's, capped at the end of the video track.
    public let duration: Double
    public let videoTrackID: CMPersistentTrackID
    public let videoTimeRange: TimeRange
    /// Upright frame size in pixels (after `preferredTransform`).
    public let size: CGSize
    public let orientation: CGImagePropertyOrientation
    /// The track's display transform, normalized so the upright frame starts
    /// at (0, 0) (some files omit the translation part).
    public let preferredTransform: CGAffineTransform
    /// Best guess at the frame rate (max of nominal and 1/min frame duration, ≤ 60).
    public let frameRate: Double
    /// Average video data rate of the source, bits per second (0 if unknown).
    public let videoBitrate: Double
    public let audioTracks: [AudioTrackInfo]
    /// The webcam, when it was recorded as its own track.
    public let camera: CameraTrackInfo?

    public static func load(url: URL) async throws -> SourceMedia {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration).seconds
        var screenTracks: [AVAssetTrack] = []
        var cameraTrack: AVAssetTrack?
        for track in try await asset.loadTracks(withMediaType: .video) {
            if cameraTrack == nil, await RecordingTracks.name(of: track)?.lowercased() == RecordingTracks.cameraName {
                cameraTrack = track
            } else {
                screenTracks.append(track)
            }
        }
        guard let videoTrack = screenTracks.first else {
            throw VideoEditorError.noVideoTrack
        }
        let (naturalSize, transform, nominalRate, minFrameDuration, videoRange) = try await videoTrack.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .minFrameDuration, .timeRange
        )
        let dataRate = (try? await videoTrack.load(.estimatedDataRate)) ?? 0

        let orientation = Self.orientation(for: transform)
        let size: CGSize = switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored: CGSize(width: naturalSize.height, height: naturalSize.width)
        default: naturalSize
        }

        var frameRate = Double(nominalRate)
        if minFrameDuration.isValid, minFrameDuration.seconds > 0 {
            frameRate = max(frameRate, 1 / minFrameDuration.seconds)
        }
        frameRate = min(frameRate, 60)

        var audio: [AVAssetTrack] = []
        var names: [String?] = []
        var ranges: [TimeRange] = []
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let name = await RecordingTracks.name(of: track)
            // The recorder's "Mix" track (system + mic for players that play
            // one track) duplicates the separate tracks the editor mixes itself.
            if name?.lowercased() == RecordingTracks.mixName { continue }
            audio.append(track)
            names.append(name)
            let range = try await track.load(.timeRange)
            ranges.append(TimeRange(start: range.start.seconds, end: range.end.seconds))
        }
        let roles = RecordingTracks.resolveRoles(names: names)
        let audioTracks = audio.indices.map { index in
            AudioTrackInfo(
                trackID: audio[index].trackID,
                role: roles[index].role,
                label: roles[index].label,
                timeRange: ranges[index]
            )
        }

        // Edit the span that has pictures: audio running past the last video
        // frame would otherwise end exports on empty frames.
        var editable = duration.isFinite ? duration : 0
        let videoEnd = videoRange.end.seconds
        if videoEnd.isFinite, videoEnd > 0 { editable = min(editable, videoEnd) }

        var camera: CameraTrackInfo?
        if let cameraTrack {
            let (size, transform, range, segments) = try await cameraTrack.load(.naturalSize, .preferredTransform, .timeRange, .segments)
            let orientation = Self.orientation(for: transform)
            let upright: CGSize = switch orientation {
            case .left, .right, .leftMirrored, .rightMirrored: CGSize(width: size.height, height: size.width)
            default: size
            }
            let firstFrame = segments.first { !$0.isEmpty }?.timeMapping.target.start.seconds
            let firstFrameTime = firstFrame.flatMap { $0.isFinite ? $0 : nil } ?? range.start.seconds
            var clock = CameraClock.detect(cameraEnd: range.end.seconds, firstFrameTime: firstFrameTime, screenEnd: editable)
            if !clock.isInStep {
                // Only drifted-looking tracks pay for reading the sample index
                // (milliseconds: no frame data is read).
                let regular = await Self.regularFrameTimesStart(of: cameraTrack, segments: segments)
                clock = CameraClock.detect(cameraEnd: range.end.seconds, firstFrameTime: firstFrameTime,
                                           screenEnd: editable, regularSince: regular)
                Log.editor.info("Camera drifted: in step until \(clock.driftStart, format: .fixed(precision: 1)) s, then \(clock.scale, format: .fixed(precision: 5))×")
            }
            camera = CameraTrackInfo(
                trackID: cameraTrack.trackID, size: upright, orientation: orientation,
                timeRange: TimeRange(start: range.start.seconds, end: range.end.seconds),
                firstFrameTime: firstFrameTime,
                clock: clock
            )
        }

        return SourceMedia(
            url: url,
            asset: asset,
            duration: editable,
            videoTrackID: videoTrack.trackID,
            videoTimeRange: TimeRange(start: videoRange.start.seconds, end: videoRange.end.seconds),
            size: size,
            orientation: orientation,
            preferredTransform: Self.normalized(transform, naturalSize: naturalSize),
            frameRate: frameRate,
            videoBitrate: Double(dataRate.isFinite ? dataRate : 0),
            audioTracks: audioTracks,
            camera: camera
        )
    }

    /// Resolves the AVFoundation tracks (cheap: the asset has them loaded).
    public func loadTracks() async throws -> sending LoadedTracks {
        guard let video = try await asset.loadTrack(withTrackID: videoTrackID) else {
            throw VideoEditorError.noVideoTrack
        }
        var audio: [CMPersistentTrackID: AVAssetTrack] = [:]
        for info in audioTracks {
            if let track = try await asset.loadTrack(withTrackID: info.trackID) { audio[info.trackID] = track }
        }
        var camera: AVAssetTrack?
        if let info = self.camera { camera = try await asset.loadTrack(withTrackID: info.trackID) }
        return LoadedTracks(video: video, audio: audio, camera: camera)
    }

    /// Where `track`'s frame times start running exactly regular to the end
    /// (`CameraClock.regularSince`), as track time. Reads the sample index
    /// only; `nil` for tracks edited into more than one piece.
    static func regularFrameTimesStart(of track: AVAssetTrack, segments: [AVAssetTrackSegment]) async -> Double? {
        let pieces = segments.filter { !$0.isEmpty }
        guard pieces.count == 1, let mapping = pieces.first?.timeMapping,
              (try? await track.load(.canProvideSampleCursors)) == true,
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return nil }
        var times = [cursor.presentationTimeStamp]
        while cursor.stepInDecodeOrder(byCount: 1) == 1 { times.append(cursor.presentationTimeStamp) }
        times.sort { $0 < $1 }
        guard let media = CameraClock.regularSince(times) else { return nil }
        let trackTime = (media - mapping.source.start + mapping.target.start).seconds
        return trackTime.isFinite ? trackTime : nil
    }

    static func orientation(for transform: CGAffineTransform) -> CGImagePropertyOrientation {
        // Matrices built with `rotationAngle:` carry float noise (cos π/2 ≈ 6e-17).
        switch (transform.a.rounded(), transform.b.rounded(), transform.c.rounded(), transform.d.rounded()) {
        case (0, 1, -1, 0): .right
        case (0, -1, 1, 0): .left
        case (-1, 0, 0, -1): .down
        default: .up
        }
    }

    /// Shifts `transform` so the transformed frame's origin is (0, 0).
    static func normalized(_ transform: CGAffineTransform, naturalSize: CGSize) -> CGAffineTransform {
        let bounds = CGRect(origin: .zero, size: naturalSize).applying(transform)
        return transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
    }
}
