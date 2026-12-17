import AppCore
import AVFoundation
import CoreGraphics

/// A playable/exportable edit: the composition plus how to draw and mix it.
/// Not `Sendable` (AVFoundation mutable objects); build it where it's used.
public struct EditComposition {
    public let composition: AVMutableComposition
    /// `nil` only for preview of an unedited frame (the player shows the track as is).
    public let videoComposition: AVVideoComposition?
    public let audioMix: AVAudioMix?
    public let plan: RenderPlan
    public let timeline: Timeline
    /// The looped background movie's track in `composition`, if any.
    public let backgroundTrackID: CMPersistentTrackID?
    /// The webcam track in `composition`, if the source has one (ADR-25).
    public let cameraTrackID: CMPersistentTrackID?
    /// The screen recording's track in `composition`.
    public let videoTrackID: CMPersistentTrackID
    /// Each lane's imported movies, one track per lane (ADR-50).
    public let clipTrackIDs: [MediaClip.Lane: CMPersistentTrackID]
    /// The mix's inputs and what each one plays.
    public let audioInputs: [AudioInput]
    /// Output times where a clip's sound replaces the microphone (MD-6).
    public let microphoneSilences: [TimeRange]
    /// Whether at least one unmuted, non-silent audio track is included.
    public let hasAudibleAudio: Bool

    public var duration: Double { composition.duration.seconds }
}

/// One audio track of an `EditComposition` and what it plays.
public struct AudioInput: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        /// A track of the recording.
        case source(AudioRole)
        /// Imported clips' sound in place of the microphone (MD-6); it
        /// follows the microphone's volume.
        case clip
    }

    public let trackID: CMPersistentTrackID
    public let kind: Kind

    /// The volume control that sets this input's level.
    var role: AudioRole {
        switch kind {
        case let .source(role): role
        case .clip: .microphone
        }
    }
}

/// Builds `AVMutableComposition` + video composition + audio mix from a
/// project (ARCHITECTURE §4.3). Kept ranges are inserted per track, speed
/// segments are applied with `scaleTimeRange`, and frames are drawn by
/// `VideoEditCompositor` only when something actually changes the picture.
public enum CompositionBuilder {
    /// Timescale for converting model seconds to `CMTime` (divisible by
    /// 24/25/30/48/50/60 fps and fine-grained enough for audio edits).
    public static let timescale: CMTimeScale = 60_000

    public struct Options: Sendable {
        /// MP4 resolution cap (shorter side), `nil` = canvas size.
        public var shortSideCap: Double?
        /// MP4 export size (shorter side, up or down), `nil` = canvas size.
        public var shortSide: Double?
        /// MP4 export size as a fraction of the canvas, `nil` = canvas size.
        public var scale: Double?
        /// GIF width cap, `nil` = canvas width.
        public var width: Int?
        public var frameRate: Int
        public var zoomEnabled: Bool
        /// Exports always need a video composition (sizing, fps); the preview
        /// skips it when frames are unchanged.
        public var forceVideoComposition: Bool
        /// The preview keeps muted tracks so volume changes don't need a rebuild.
        public var includeMutedAudio: Bool
        /// The preview separates the camera background faster and coarser.
        public var cameraMatteQuality: CameraMatte.Quality
        /// Where follow zooms look (`FollowCamera`); without them they stay put.
        public var zoomPaths: ZoomPaths

        public init(
            shortSideCap: Double? = nil,
            shortSide: Double? = nil,
            scale: Double? = nil,
            width: Int? = nil,
            frameRate: Int = 30,
            zoomEnabled: Bool = true,
            forceVideoComposition: Bool = true,
            includeMutedAudio: Bool = false,
            cameraMatteQuality: CameraMatte.Quality = .balanced,
            zoomPaths: ZoomPaths = [:]
        ) {
            self.shortSideCap = shortSideCap
            self.shortSide = shortSide
            self.scale = scale
            self.width = width
            self.frameRate = frameRate
            self.zoomEnabled = zoomEnabled
            self.forceVideoComposition = forceVideoComposition
            self.includeMutedAudio = includeMutedAudio
            self.cameraMatteQuality = cameraMatteQuality
            self.zoomPaths = zoomPaths
        }

        public static func preview(frameRate: Double, zoomEnabled: Bool = true, zoomPaths: ZoomPaths = [:]) -> Options {
            // Cap the preview canvas: the window is never larger than this, and
            // the GPU work per frame drops a lot for Retina-sized recordings.
            Options(
                shortSideCap: 1080,
                frameRate: Int(frameRate.rounded()).clamped(to: 24...60),
                zoomEnabled: zoomEnabled,
                forceVideoComposition: false,
                includeMutedAudio: true,
                cameraMatteQuality: .fast,
                zoomPaths: zoomPaths
            )
        }
    }

    public static func cmTime(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: timescale)
    }

    public static func cmRange(_ range: TimeRange) -> CMTimeRange {
        CMTimeRange(start: cmTime(range.start), end: cmTime(range.end))
    }

    /// - Parameter voiceProgress: 0…1 while the cleaned-up voice is made
    ///   (only when it isn't cached yet).
    public static func build(
        source: SourceMedia,
        project: VideoEditProject,
        options: Options,
        voiceProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> sending EditComposition {
        var tracks = try await source.loadTracks()
        // Exports get the cleaned-up voice, processing it now if needed.
        if let voice = project.voice, voice.isActive, let microphone = source.audioTracks.first(where: { $0.role == .microphone }) {
            let output = try await VoiceProcessor.process(source: source.url, microphoneTrackID: microphone.trackID,
                                                          settings: voice, progress: voiceProgress)
            tracks.processedVoice = try await ProcessedVoice.load(output)
        }
        let background = await BackgroundVideo.load(for: project)
        let clipMedia = await ClipMedia.load(for: project)
        return try build(source: source, tracks: tracks, project: project, options: options, background: background, clipMedia: clipMedia)
    }

    /// - Parameters:
    ///   - background: the project's background movie (load it with
    ///     `BackgroundVideo.load(for:)`); ignored unless the fill is that movie.
    ///   - clipMedia: the movies of the project's clips (`ClipMedia.load(for:)`);
    ///     clips of movies missing from it don't show.
    public static func build(
        source: SourceMedia,
        tracks: LoadedTracks,
        project: VideoEditProject,
        options: Options,
        background: BackgroundVideo? = nil,
        clipMedia: ClipMedia = ClipMedia()
    ) throws -> EditComposition {
        let signpostID = Log.signposter.makeSignpostID()
        let interval = Log.signposter.beginInterval("buildComposition", id: signpostID)
        defer { Log.signposter.endInterval("buildComposition", interval) }

        let timeline = Timeline(project: project)
        guard timeline.outputDuration > 0 else { throw VideoEditorError.emptyTimeline }

        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw VideoEditorError.compositionFailed("Couldn't add a video track")
        }
        videoTrack.preferredTransform = source.preferredTransform

        // The webcam, edited exactly like the screen (same cuts and speeds).
        var cameraTrack: AVMutableCompositionTrack?
        if source.camera != nil, tracks.camera != nil {
            cameraTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        }

        // Audio tracks, each tagged with its role for the mix.
        // `shift`: where the inserted track's time 0 sits on the source timeline
        // (the processed voice file starts at the microphone track's start).
        var audioTracks: [(composition: AVMutableCompositionTrack, source: AudioTrackInfo, track: AVAssetTrack, volume: Double, shift: Double)] = []
        for info in source.audioTracks {
            guard var sourceTrack = tracks.audio[info.trackID] else { continue }
            var shift = 0.0
            if info.role == .microphone, project.voice?.isActive == true, let voice = tracks.processedVoice {
                sourceTrack = voice.track
                shift = voice.startTime
            }
            let volume = project.trackVolumes[info.role].effectiveVolume
            guard options.includeMutedAudio || volume > 0 else { continue }
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            audioTracks.append((track, info, sourceTrack, volume, shift))
        }

        // Imported movies (ADR-50): one video track per lane, and one audio
        // track per lane for clips whose sound replaces the microphone (MD-6).
        var clipLanes: [ClipLane] = []
        var clipAudioLanes: [ClipLane] = []
        for lane in MediaClip.Lane.allCases {
            let movies = project.clips(in: lane).compactMap { clip in clipMedia.movies[clip.mediaID].map { (clip, $0) } }
            if !movies.isEmpty, let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                clipLanes.append(ClipLane(lane: lane, track: track, clips: movies))
            }
            let sounding = movies.filter { $0.0.sound == .replacesMicrophone && $0.1.audio != nil }
            if !sounding.isEmpty, let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                clipAudioLanes.append(ClipLane(lane: lane, track: track, clips: sounding))
            }
        }

        // Insert kept pieces back to back; scale the ones with a speed change.
        var cursor = CMTime.zero
        for segment in timeline.segments {
            let pieceStart = cursor
            let pieceDuration = cmTime(segment.source.end) - cmTime(segment.source.start)
            guard pieceDuration > .zero else { continue }

            if let range = segment.source.intersection(source.videoTimeRange) {
                let offset = cmTime(range.start) - cmTime(segment.source.start)
                try videoTrack.insertTimeRange(cmRange(range), of: tracks.video, at: pieceStart + offset)
            }
            if let cameraTrack, let camera = tracks.camera, let info = source.camera {
                try insertCamera(info, of: camera, into: cameraTrack, for: segment.source,
                                 at: pieceStart, sourceDuration: source.duration)
            }
            for audio in audioTracks {
                // Never past the last video frame (see `SourceMedia.duration`).
                guard let range = segment.source.intersection(audio.source.timeRange)?
                    .intersection(TimeRange(start: 0, end: source.duration)) else { continue }
                var offset = cmTime(range.start) - cmTime(segment.source.start)
                var shifted = TimeRange(start: range.start - audio.shift, end: range.end - audio.shift)
                // A file starting after the track's nominal start has nothing before its first sample.
                if shifted.start < 0 {
                    offset = offset + cmTime(-shifted.start)
                    shifted.start = 0
                }
                guard shifted.end > shifted.start else { continue }
                try audio.composition.insertTimeRange(cmRange(shifted), of: audio.track, at: pieceStart + offset)
            }
            for lane in clipLanes {
                for (clip, movie) in lane.clips {
                    try insertClip(clip, from: movie.video, frames: movie.videoRange, piece: segment.source, at: pieceStart, into: lane.track)
                }
            }
            for lane in clipAudioLanes {
                for (clip, movie) in lane.clips {
                    guard let audio = movie.audio, let range = movie.audioRange else { continue }
                    try insertClip(clip, from: audio, frames: range, piece: segment.source, at: pieceStart, into: lane.track)
                }
            }

            if abs(segment.rate - 1) > 1e-6 {
                let scaled = CMTimeMultiplyByFloat64(pieceDuration, multiplier: 1 / segment.rate)
                composition.scaleTimeRange(CMTimeRange(start: pieceStart, duration: pieceDuration), toDuration: scaled)
                cursor = pieceStart + scaled
            } else {
                cursor = pieceStart + pieceDuration
            }
        }

        // The background movie, looped over the whole output. Inserted after
        // the speed changes: `scaleTimeRange` would otherwise retime it too.
        var backgroundTrackID: CMPersistentTrackID?
        if let background, background.url == project.background.fill.videoURL,
           let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let total = composition.duration
            let loop = cmTime(background.duration)
            var at = CMTime.zero
            while at < total {
                let piece = CMTimeMinimum(loop, total - at)
                try track.insertTimeRange(CMTimeRange(start: .zero, duration: piece), of: background.track, at: at)
                at = at + piece
            }
            backgroundTrackID = track.trackID
        }

        let plan = RenderPlan(
            project: project,
            sourceSize: source.size,
            orientation: source.orientation,
            shortSideCap: options.shortSideCap,
            shortSide: options.shortSide,
            scale: options.scale,
            width: options.width,
            zoomEnabled: options.zoomEnabled,
            backgroundOrientation: background?.orientation ?? .up,
            hasCameraTrack: cameraTrack != nil,
            cameraOrientation: source.camera?.orientation ?? .up,
            cameraMatteQuality: options.cameraMatteQuality,
            zoomPaths: options.zoomPaths
        )
        let clipTrackIDs = Dictionary(uniqueKeysWithValues: clipLanes.map { ($0.lane, $0.track.trackID) })
        let videoComposition = makeVideoComposition(
            plan: plan,
            source: source,
            videoTrackID: videoTrack.trackID,
            backgroundTrackID: backgroundTrackID,
            cameraTrackID: cameraTrack?.trackID,
            clipTrackIDs: clipTrackIDs,
            duration: composition.duration,
            frameRate: options.frameRate,
            force: options.forceVideoComposition
        )

        let inputs = audioTracks.map { AudioInput(trackID: $0.composition.trackID, kind: .source($0.source.role)) }
            + clipAudioLanes.map { AudioInput(trackID: $0.track.trackID, kind: .clip) }
        // Only where a clip's sound track actually has sound.
        let heard = clipAudioLanes.flatMap { lane in
            lane.clips.compactMap { clip, movie -> TimeRange? in
                guard let audio = movie.audioRange else { return nil }
                return clip.range.intersection(TimeRange(start: clip.sourceTime(atMedia: audio.start), end: clip.sourceTime(atMedia: audio.end)))
            }
        }
        let silences = microphoneSilences(heard: heard, timeline: timeline)
        let audioMix = audioMix(for: composition, inputs: inputs, volumes: project.trackVolumes, timeline: timeline, silences: silences)
        let micVolume = project.trackVolumes.microphone.effectiveVolume

        return EditComposition(
            composition: composition,
            videoComposition: videoComposition,
            audioMix: audioMix,
            plan: plan,
            timeline: timeline,
            backgroundTrackID: backgroundTrackID,
            cameraTrackID: cameraTrack?.trackID,
            videoTrackID: videoTrack.trackID,
            clipTrackIDs: clipTrackIDs,
            audioInputs: inputs,
            microphoneSilences: silences,
            hasAudibleAudio: audioTracks.contains { $0.volume > 0 } || (!clipAudioLanes.isEmpty && micVolume > 0)
        )
    }

    /// A lane of imported clips and the composition track it fills.
    private struct ClipLane {
        let lane: MediaClip.Lane
        let track: AVMutableCompositionTrack
        let clips: [(MediaClip, ClipMedia.Movie)]
    }

    /// Inserts the part of `clip` that shows in a kept piece (`piece`, in
    /// source seconds, output from `pieceStart`) into `track`: the clip's
    /// media where `frames` (media seconds) has some, scaled when the clip
    /// plays at a drift-corrected rate. The piece's speed change is applied
    /// afterwards to the whole composition.
    private static func insertClip(_ clip: MediaClip, from sourceTrack: AVAssetTrack, frames: TimeRange, piece: TimeRange,
                                   at pieceStart: CMTime, into track: AVMutableCompositionTrack) throws {
        let available = TimeRange(start: clip.sourceTime(atMedia: frames.start), end: clip.sourceTime(atMedia: frames.end))
        guard let shown = piece.intersection(clip.range)?.intersection(available), shown.duration > 1e-3 else { return }
        let media = TimeRange(start: clip.mediaTime(atSource: shown.start), end: clip.mediaTime(atSource: shown.end))
        let at = pieceStart + cmTime(shown.start) - cmTime(piece.start)
        try track.insertTimeRange(cmRange(media), of: sourceTrack, at: at)
        let inserted = cmTime(media.end) - cmTime(media.start)
        let target = cmTime(shown.end) - cmTime(shown.start)
        if inserted != target, target > .zero {
            track.scaleTimeRange(CMTimeRange(start: at, duration: inserted), toDuration: target)
        }
    }

    /// Output times of `ranges` (source seconds where a clip's sound replaces
    /// the microphone), merged.
    static func microphoneSilences(heard ranges: [TimeRange], timeline: Timeline) -> [TimeRange] {
        var silences: [TimeRange] = []
        for range in ranges {
            for segment in timeline.segments {
                guard let kept = segment.source.intersection(range), kept.duration > 0 else { continue }
                let start = segment.outputStart + (kept.start - segment.source.start) / segment.rate
                silences.append(TimeRange(start: start, end: start + kept.duration / segment.rate))
            }
        }
        return TimeRange.merged(silences)
    }

    /// Inserts the camera for one kept piece of the recording (`piece`, in
    /// recording time), at `pieceStart` in the composition: the same cut as
    /// the screen. A drifted camera (CAM-8) is read where its own clock has
    /// that moment and stretched back to the piece's length, so the camera
    /// stays on the voice through every cut.
    private static func insertCamera(
        _ info: CameraTrackInfo,
        of camera: AVAssetTrack,
        into track: AVMutableCompositionTrack,
        for piece: TimeRange,
        at pieceStart: CMTime,
        sourceDuration: Double
    ) throws {
        let clock = info.clock
        let covered = TimeRange(start: clock.recordingTime(at: info.timeRange.start), end: clock.recordingTime(at: info.timeRange.end))
        guard var range = piece.intersection(covered)?.intersection(TimeRange(start: 0, end: sourceDuration)) else { return }
        func at(_ time: Double) -> CMTime { pieceStart + cmTime(time) - cmTime(piece.start) }

        // A camera that started after the screen shows its first frame
        // until then, rather than popping in late (CAM-7). That covers
        // every kept part before it, including segments ending before it.
        let firstFrameTime = clock.recordingTime(at: info.firstFrameTime)
        if range.start < firstFrameTime {
            let holdEnd = min(range.end, firstFrameTime)
            let hold = cmTime(holdEnd) - cmTime(range.start)
            if hold > .zero {
                let firstFrame = CMTimeRange(start: cmTime(info.firstFrameTime), duration: CMTime(value: 1, timescale: 600))
                try track.insertTimeRange(firstFrame, of: camera, at: at(range.start))
                track.scaleTimeRange(CMTimeRange(start: at(range.start), duration: firstFrame.duration), toDuration: hold)
            }
            range.start = holdEnd
        }
        guard range.end > range.start else { return }

        // In step before the drift starts, stretched after it.
        var parts = [range]
        if !clock.isInStep, range.start < clock.driftStart, clock.driftStart < range.end {
            parts = [TimeRange(start: range.start, end: clock.driftStart), TimeRange(start: clock.driftStart, end: range.end)]
        }
        for part in parts {
            let cameraRange = CMTimeRange(start: cmTime(clock.cameraTime(at: part.start)), end: cmTime(clock.cameraTime(at: part.end)))
            let duration = cmTime(part.end) - cmTime(part.start)
            try track.insertTimeRange(cameraRange, of: camera, at: at(part.start))
            if cameraRange.duration != duration {
                track.scaleTimeRange(CMTimeRange(start: at(part.start), duration: cameraRange.duration), toDuration: duration)
            }
        }
    }

    /// The video composition for `plan` over a composition whose video track is
    /// `videoTrackID`. The editor calls this directly when only zoom or
    /// background changed, to swap it on the current player item.
    ///
    /// - Parameter force: return a built-in-compositor composition (orient +
    ///   scale) when the plan doesn't need the custom one; otherwise `nil`.
    public static func makeVideoComposition(
        plan: RenderPlan,
        source: SourceMedia,
        videoTrackID: CMPersistentTrackID,
        backgroundTrackID: CMPersistentTrackID? = nil,
        cameraTrackID: CMPersistentTrackID? = nil,
        clipTrackIDs: [MediaClip.Lane: CMPersistentTrackID] = [:],
        duration: CMTime,
        frameRate: Int,
        force: Bool
    ) -> AVVideoComposition? {
        let outputRange = CMTimeRange(start: .zero, duration: duration)
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, frameRate)))

        let videoComposition: AVMutableVideoComposition
        if plan.needsCustomCompositor {
            videoComposition = AVMutableVideoComposition()
            videoComposition.customVideoCompositorClass = VideoEditCompositor.self
            videoComposition.instructions = [
                VideoEditInstruction(
                    timeRange: outputRange,
                    sourceTrackID: videoTrackID,
                    backgroundTrackID: backgroundTrackID,
                    cameraTrackID: plan.camera == nil ? nil : cameraTrackID,
                    clipTrackIDs: clipTrackIDs,
                    renderer: FrameRenderer(plan: plan)
                ),
            ]
        } else if force || cameraTrackID != nil || !clipTrackIDs.isEmpty {
            // Built-in compositor: orient + scale only. Much cheaper per frame.
            // Also when a (hidden) camera track exists: without a video
            // composition the player would stack both video tracks.
            videoComposition = AVMutableVideoComposition()
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = outputRange
            let layer = AVMutableVideoCompositionLayerInstruction()
            layer.trackID = videoTrackID
            let scale = CGAffineTransform(
                scaleX: plan.renderSize.width / max(1, source.size.width),
                y: plan.renderSize.height / max(1, source.size.height)
            )
            layer.setTransform(source.preferredTransform.concatenating(scale), at: .zero)
            instruction.layerInstructions = [layer]
            videoComposition.instructions = [instruction]
        } else {
            return nil
        }
        videoComposition.renderSize = plan.renderSize
        videoComposition.frameDuration = frameDuration
        videoComposition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        videoComposition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        videoComposition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return videoComposition
    }

    /// A fresh audio mix for the preview player when only volumes changed.
    public static func audioMix(for edit: EditComposition, volumes: TrackVolumes) -> AVAudioMix? {
        audioMix(for: edit.composition, inputs: edit.audioInputs, volumes: volumes, timeline: edit.timeline, silences: edit.microphoneSilences)
    }

    /// Each input at its volume, faded around joins; the microphone also
    /// silent over `silences` (output times).
    static func audioMix(for composition: AVComposition, inputs: [AudioInput], volumes: TrackVolumes, timeline: Timeline,
                         silences: [TimeRange]) -> AVMutableAudioMix? {
        let joins = joinTimes(timeline)
        let parameters = inputs.compactMap { input -> AVMutableAudioMixInputParameters? in
            guard let track = composition.track(withTrackID: input.trackID) else { return nil }
            let isMicrophone = input.kind == .source(.microphone)
            return mixParameters(for: track, volume: volumes[input.role].effectiveVolume, joins: joins,
                                 silences: isMicrophone ? silences : [])
        }
        guard !parameters.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = parameters
        return mix
    }

    /// Length of the fade out and back in at each join (AE-9): long enough
    /// that a cut doesn't click, too short to hear as a dip.
    public static let joinFade = 0.008

    /// Output times where removed footage was spliced out: consecutive
    /// segments that aren't contiguous in the source. Speed changes alone
    /// don't make a join.
    public static func joinTimes(_ timeline: Timeline) -> [Double] {
        zip(timeline.segments, timeline.segments.dropFirst()).compactMap { previous, next in
            abs(previous.source.end - next.source.start) > 1e-6 ? next.outputStart : nil
        }
    }

    /// How long the microphone takes to fade out and back in around a
    /// clip whose sound replaces it (MD-6).
    public static let silenceFade = 0.05

    /// `volume` with a short fade out and in around every join, and silent
    /// over `silences` (output times), fading over `silenceFade`.
    static func mixParameters(for track: AVAssetTrack, volume: Double, joins: [Double],
                              silences: [TimeRange] = []) -> AVMutableAudioMixInputParameters {
        let parameters = AVMutableAudioMixInputParameters(track: track)
        let level = Float(volume)
        parameters.audioTimePitchAlgorithm = .spectral
        let envelope = volumeEnvelope(joins: joins, silences: silences)
        parameters.setVolume(level * Float(envelope.first?.gain ?? 1), at: .zero)
        guard level > 0 else { return parameters }
        for (from, to) in zip(envelope, envelope.dropFirst()) where from.gain != to.gain && to.time - from.time > 1e-4 {
            parameters.setVolumeRamp(fromStartVolume: level * Float(from.gain), toEndVolume: level * Float(to.gain),
                                     timeRange: CMTimeRange(start: cmTime(from.time), end: cmTime(to.time)))
        }
        return parameters
    }

    /// The gain (0…1) at each point where it changes direction: dips to 0
    /// at every join and over every silence. Linear between points.
    static func volumeEnvelope(joins: [Double], silences: [TimeRange]) -> [(time: Double, gain: Double)] {
        func gain(at time: Double) -> Double {
            var gain = 1.0
            // The tolerance keeps a fade's last breakpoint at exactly 1.
            for join in joins where abs(time - join) < joinFade - 1e-9 {
                gain = min(gain, abs(time - join) / joinFade)
            }
            for silence in silences {
                if time >= silence.start, time <= silence.end { return 0 }
                if time < silence.start, silence.start - time < silenceFade - 1e-9 { gain = min(gain, (silence.start - time) / silenceFade) }
                if time > silence.end, time - silence.end < silenceFade - 1e-9 { gain = min(gain, (time - silence.end) / silenceFade) }
            }
            return gain
        }
        var times: [Double] = [0]
        for join in joins { times += [join - joinFade, join, join + joinFade] }
        for silence in silences { times += [silence.start - silenceFade, silence.start, silence.end, silence.end + silenceFade] }
        var points: [(time: Double, gain: Double)] = []
        for time in times.filter({ $0 >= 0 }).sorted() where points.last.map({ time - $0.time > 1e-6 }) ?? true {
            points.append((time, gain(at: time)))
        }
        return points
    }
}
