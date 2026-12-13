import AppCore
import CoreGraphics
import Foundation
import ImageIO

/// An imported picture or movie (PRD MD-1, ADR-50), copied into
/// `MediaLibrary.directory`. Clips (`MediaClip`) place it on the recording.
public struct MediaItem: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// A movie, or an animated GIF turned into one on import.
        case video
        /// A still picture.
        case picture
    }

    public var id: UUID
    public var kind: Kind
    /// The copy's file name in `MediaLibrary.directory`.
    public var fileName: String
    /// The original file's name, shown in the Media pane.
    public var name: String
    /// Seconds of picture; 0 for a still.
    public var duration: Double
    /// Upright size, pixels.
    public var size: CGSize
    public var hasAudio: Bool
    /// Imported from an animated GIF (stored as a movie with transparency).
    public var wasGIF: Bool
    /// `CGImagePropertyOrientation` raw value that turns a movie's frames upright.
    public var orientationValue: UInt32

    public init(id: UUID = UUID(), kind: Kind, fileName: String, name: String, duration: Double, size: CGSize,
                hasAudio: Bool = false, wasGIF: Bool = false, orientation: CGImagePropertyOrientation = .up) {
        self.id = id
        self.kind = kind
        self.fileName = fileName
        self.name = name
        self.duration = duration
        self.size = size
        self.hasAudio = hasAudio
        self.wasGIF = wasGIF
        self.orientationValue = orientation.rawValue
    }

    public var url: URL { MediaLibrary.directory.appendingPathComponent(fileName) }
    public var orientation: CGImagePropertyOrientation { CGImagePropertyOrientation(rawValue: orientationValue) ?? .up }
    public var isMovie: Bool { kind == .video }
}

/// An imported item placed on the recording (PRD MD-2, ADR-50). Times are
/// **source** seconds, like zooms, so cuts and speed changes keep a clip on
/// the same footage. Clips in one lane never overlap.
public struct MediaClip: Codable, Hashable, Sendable, Identifiable {
    /// What the clip covers (MD-3).
    public enum Role: String, Codable, CaseIterable, Sendable, Identifiable {
        /// In place of the screen recording, inside its padding, corners and shadow.
        case screen
        /// The whole video, background included.
        case fullFrame
        /// In place of the webcam, through the camera layer (MD-4).
        case camera

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .screen: "Screen"
            case .fullFrame: "Full Frame"
            case .camera: "Camera"
            }
        }

        public var symbol: String {
            switch self {
            case .screen: "rectangle.inset.filled"
            case .fullFrame: "rectangle.fill"
            case .camera: "person.crop.square"
            }
        }

        public var lane: Lane { self == .camera ? .camera : .main }
    }

    /// Screen and Full Frame clips share a lane; camera clips have their own.
    public enum Lane: Sendable, CaseIterable {
        case main
        case camera
    }

    public enum Fit: String, Codable, CaseIterable, Sendable, Identifiable {
        /// All of the clip, with bars where its shape differs.
        case fit
        /// Covers the area, cropping what overflows.
        case fill

        public var id: String { rawValue }
        public var title: String { self == .fit ? "Fit" : "Fill" }
    }

    /// The clip's own sound (MD-6).
    public enum Sound: String, Codable, CaseIterable, Sendable, Identifiable {
        /// Silent; the microphone continues.
        case muted
        /// Plays instead of the microphone for the clip's range.
        case replacesMicrophone

        public var id: String { rawValue }
        public var title: String { self == .muted ? "Muted" : "Replaces Microphone" }
    }

    /// Where a camera clip shows within its range (MD-4).
    public enum CameraScope: String, Codable, CaseIterable, Sendable, Identifiable {
        /// Wherever the camera layer is drawn.
        case always
        /// Only while the camera fills the frame (Camera Only, CAM-6); the
        /// webcam stays in its usual place.
        case whenFull

        public var id: String { rawValue }
        public var title: String { self == .always ? "Everywhere" : "Camera Only" }
    }

    public var id: UUID
    public var mediaID: MediaItem.ID
    /// Where the clip shows, in source seconds.
    public var range: TimeRange
    /// Media seconds shown at `range.start` (slip, MD-2; sync, MD-5).
    public var offset: Double
    /// Media seconds per recording second: 1, or a clock-drift correction
    /// from Sync to Recording (ADR-51).
    public var rate: Double
    public var role: Role
    public var fit: Fit
    /// Seconds to fade in and out, 0…`maximumCrossfade` (MD-3).
    public var crossfade: Double
    public var sound: Sound
    public var cameraScope: CameraScope
    /// A picture slowly pushes in while it shows (MD-8).
    public var pushIn: Bool
    /// How sure Sync to Recording was (MD-5); `nil` when placed by hand.
    public var syncConfidence: Double?

    public init(
        id: UUID = UUID(),
        mediaID: MediaItem.ID,
        range: TimeRange,
        offset: Double = 0,
        rate: Double = 1,
        role: Role = .screen,
        fit: Fit = .fill,
        crossfade: Double = 0,
        sound: Sound = .muted,
        cameraScope: CameraScope = .always,
        pushIn: Bool = false,
        syncConfidence: Double? = nil
    ) {
        self.id = id
        self.mediaID = mediaID
        self.range = range
        self.offset = offset
        self.rate = rate
        self.role = role
        self.fit = fit
        self.crossfade = crossfade
        self.sound = sound
        self.cameraScope = cameraScope
        self.pushIn = pushIn
        self.syncConfidence = syncConfidence
    }

    /// Pictures' length when placed (MD-2).
    public static let pictureDuration: Double = 4
    public static let minimumDuration: Double = 0.3
    public static let maximumCrossfade: Double = 1
    /// How far a picture has pushed in by the end of its clip (MD-8).
    public static let pushInScale: Double = 1.08

    public var lane: Lane { role.lane }

    /// What the clip puts into the composition's tracks. A change to
    /// anything else (fit, crossfade, push-in, role within a lane) only
    /// redraws.
    struct TrackPlacement: Hashable {
        var mediaID: MediaItem.ID
        var range: TimeRange
        var offset: Double
        var rate: Double
        var lane: Lane
        var sound: Sound
    }

    var trackPlacement: TrackPlacement {
        TrackPlacement(mediaID: mediaID, range: range, offset: offset, rate: rate, lane: lane, sound: sound)
    }

    /// The media time shown at source `time`.
    public func mediaTime(atSource time: Double) -> Double {
        offset + (time - range.start) * rate
    }

    /// The source time where media `time` shows (outside `range` too).
    public func sourceTime(atMedia time: Double) -> Double {
        range.start + (time - offset) / max(1e-6, rate)
    }

    /// How opaque the clip is at source `time`: 0 outside it, easing over
    /// `crossfade` at each end.
    public func opacity(at time: Double) -> Double {
        guard time >= range.start, time < range.end else { return 0 }
        let fade = min(crossfade, range.duration / 2)
        guard fade > 1e-3 else { return 1 }
        return ZoomMath.ease(min(1, (time - range.start) / fade, (range.end - time) / fade))
    }

    /// The push-in scale at source `time`: 1 at the start, `pushInScale` at the end.
    public func pushInScale(at time: Double) -> Double {
        guard pushIn, range.duration > 0 else { return 1 }
        let progress = ((time - range.start) / range.duration).clamped(to: 0...1)
        return 1 + (Self.pushInScale - 1) * progress
    }
}

// MARK: Editing

extension VideoEditProject {
    public func mediaItem(_ id: MediaItem.ID) -> MediaItem? {
        media.first { $0.id == id }
    }

    public func clip(_ id: MediaClip.ID) -> MediaClip? {
        clips.first { $0.id == id }
    }

    /// The lane's clips, by start.
    public func clips(in lane: MediaClip.Lane) -> [MediaClip] {
        clips.filter { $0.lane == lane }.sorted { $0.range.start < $1.range.start }
    }

    public var hasCameraClips: Bool {
        clips.contains { $0.role == .camera }
    }

    public mutating func addMedia(_ item: MediaItem) {
        guard !media.contains(where: { $0.id == item.id }) else { return }
        media.append(item)
    }

    /// Removes the item and every clip of it.
    public mutating func removeMedia(id: MediaItem.ID) {
        media.removeAll { $0.id == id }
        clips.removeAll { $0.mediaID == id }
    }

    /// Places `item` from `time` in the free stretch of the role's lane: as
    /// long as the movie (pictures last `pictureDuration`), shortened to fit.
    /// `nil` when `time` is inside a clip or there's no room. A camera clip
    /// in a recording without a webcam turns the camera layer on (MD-4).
    @discardableResult
    public mutating func addClip(_ item: MediaItem, at time: Double, role: MediaClip.Role) -> MediaClip? {
        guard media.contains(where: { $0.id == item.id }),
              let gap = freeClipRange(around: time, lane: role.lane) else { return nil }
        let length = item.isMovie ? item.duration : MediaClip.pictureDuration
        guard length >= MediaClip.minimumDuration else { return nil }
        let start = min(time.clamped(to: gap.start...gap.end), gap.end - MediaClip.minimumDuration)
        var clip = MediaClip(
            mediaID: item.id,
            range: TimeRange(start: start, end: min(gap.end, start + length)),
            role: role,
            fit: role == .screen ? .fit : .fill
        )
        if item.wasGIF { clip.fit = .fit }
        clips.append(clip)
        if role == .camera, camera == nil { camera = .standard }
        return clip
    }

    /// Replaces the clip with `clip`'s id when it fits: inside the source
    /// and its media, at least `minimumDuration`, clear of its lane's other
    /// clips. Returns whether it did (a role change can collide).
    @discardableResult
    public mutating func updateClip(_ clip: MediaClip) -> Bool {
        guard let index = clips.firstIndex(where: { $0.id == clip.id }) else { return false }
        var updated = clip
        updated.crossfade = updated.crossfade.clamped(to: 0...MediaClip.maximumCrossfade)
        // A new role can put the clip on a lane where another overlaps it,
        // which `clipBounds` (neighbors before and after) doesn't see.
        let overlaps = clips(in: updated.lane).contains {
            $0.id != updated.id && $0.range.start < updated.range.end - 1e-9 && updated.range.start < $0.range.end - 1e-9
        }
        let bounds = clipBounds(of: updated)
        guard !overlaps, updated.range.duration >= MediaClip.minimumDuration - 1e-9,
              updated.range.start >= bounds.lower - 1e-9, updated.range.end <= bounds.upper + 1e-9 else { return false }
        if updated.role == .camera, camera == nil { camera = .standard }
        clips[index] = updated
        return true
    }

    /// Moves the clip's start, keeping each media frame where it was (a trim).
    public mutating func setClipStart(id: MediaClip.ID, to time: Double) {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        let clip = clips[index]
        let bounds = clipBounds(of: clip)
        let upper = clip.range.end - MediaClip.minimumDuration
        guard upper >= bounds.lower else { return }
        let start = time.clamped(to: bounds.lower...upper)
        clips[index].offset = clip.mediaTime(atSource: start)
        clips[index].range.start = start
    }

    /// Moves the clip's end, within its media and its neighbors.
    public mutating func setClipEnd(id: MediaClip.ID, to time: Double) {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        let clip = clips[index]
        let bounds = clipBounds(of: clip)
        let lower = clip.range.start + MediaClip.minimumDuration
        guard bounds.upper >= lower else { return }
        clips[index].range.end = time.clamped(to: lower...bounds.upper)
    }

    /// Moves the clip by `shift` seconds as a whole, with its content,
    /// stopping at its neighbors and the ends of the source.
    public mutating func moveClip(id: MediaClip.ID, by shift: Double) {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        let clip = clips[index]
        let (lower, upper) = laneBounds(of: clip)
        let clamped = shift.clamped(to: (lower - clip.range.start)...max(lower - clip.range.start, upper - clip.range.end))
        clips[index].range = TimeRange(start: clip.range.start + clamped, end: clip.range.end + clamped)
    }

    /// Changes which part of a movie plays, keeping the clip where it is
    /// (MD-2): `shift` media seconds later (or earlier), within the movie.
    public mutating func slipClip(id: MediaClip.ID, by shift: Double) {
        guard let index = clips.firstIndex(where: { $0.id == id }),
              let item = mediaItem(clips[index].mediaID), item.isMovie else { return }
        let clip = clips[index]
        let span = clip.range.duration * clip.rate
        let upper = max(0, item.duration - span)
        clips[index].offset = (clip.offset + shift).clamped(to: 0...upper)
    }

    /// Moves the clip's content against the recording by `frames` (MD-5):
    /// later when positive. Slips the movie when it can, or moves the clip
    /// when the movie has no more frames that way.
    public mutating func nudgeClip(id: MediaClip.ID, frames: Int, frameDuration: Double) {
        guard frames != 0, let clip = clip(id), let index = clips.firstIndex(where: { $0.id == id }) else { return }
        let shift = Double(frames) * frameDuration
        let item = mediaItem(clip.mediaID)
        // Content later = an earlier media frame at each moment.
        let offset = clip.offset - shift * clip.rate
        let span = clip.range.duration * clip.rate
        if let item, item.isMovie, offset >= -1e-9, offset + span <= item.duration + 1e-9 {
            clips[index].offset = max(0, offset)
        } else {
            moveClip(id: id, by: shift)
        }
    }

    /// Splits the clip at source `time` into two that play on unchanged.
    /// Returns the second, or `nil` if either part would be too short.
    @discardableResult
    public mutating func splitClip(id: MediaClip.ID, at time: Double) -> MediaClip? {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return nil }
        let clip = clips[index]
        guard time - clip.range.start >= MediaClip.minimumDuration,
              clip.range.end - time >= MediaClip.minimumDuration else { return nil }
        var second = clip
        second.id = UUID()
        second.range.start = time
        second.offset = clip.mediaTime(atSource: time)
        clips[index].range.end = time
        clips.insert(second, at: index + 1)
        return second
    }

    public mutating func removeClip(id: MediaClip.ID) {
        clips.removeAll { $0.id == id }
    }

    /// Lines the clip up with the recording after Sync to Recording (MD-5):
    /// the movie's start sits at source `mediaStart` and plays at `rate`.
    /// The clip then covers as much of the movie's overlap with the
    /// recording as its lane has free. Returns whether it fit.
    @discardableResult
    public mutating func applySync(id: MediaClip.ID, mediaStart: Double, rate: Double = 1, confidence: Double) -> Bool {
        guard let index = clips.firstIndex(where: { $0.id == id }),
              let item = mediaItem(clips[index].mediaID), item.isMovie else { return false }
        let clip = clips[index]
        let coverage = TimeRange(start: mediaStart, end: mediaStart + item.duration / max(1e-6, rate))
        let candidates = freeClipRanges(in: clip.lane, excluding: clip.id)
            .compactMap { $0.intersection(coverage) }
            .filter { $0.duration >= MediaClip.minimumDuration }
        // Prefer the free stretch the clip is in, then the largest.
        guard let range = candidates.first(where: { $0.overlaps(clip.range) }) ?? candidates.max(by: { $0.duration < $1.duration })
        else { return false }
        clips[index].range = range
        clips[index].rate = rate
        clips[index].offset = (range.start - mediaStart) * rate
        clips[index].syncConfidence = confidence
        return true
    }

    /// Makes the clip as long as its media and lane allow (a camera for
    /// the whole recording, MD-4).
    public mutating func extendClip(id: MediaClip.ID) {
        guard let clip = clip(id) else { return }
        let bounds = clipBounds(of: clip)
        setClipStart(id: id, to: bounds.lower)
        setClipEnd(id: id, to: bounds.upper)
    }

    // MARK: Lanes

    /// Free stretches of `lane` within the source, ignoring `excluding`.
    func freeClipRanges(in lane: MediaClip.Lane, excluding: MediaClip.ID? = nil) -> [TimeRange] {
        var free: [TimeRange] = []
        var cursor = 0.0
        for clip in clips(in: lane) where clip.id != excluding {
            if clip.range.start > cursor { free.append(TimeRange(start: cursor, end: clip.range.start)) }
            cursor = max(cursor, clip.range.end)
        }
        if sourceDuration > cursor { free.append(TimeRange(start: cursor, end: sourceDuration)) }
        return free
    }

    /// The free stretch of `lane` containing `time`, or `nil` if `time` is
    /// inside a clip or the stretch is too short for one.
    func freeClipRange(around time: Double, lane: MediaClip.Lane) -> TimeRange? {
        freeClipRanges(in: lane).first { time >= $0.start && time < $0.end && $0.duration >= MediaClip.minimumDuration }
    }

    /// Where `clip` may extend to: its lane neighbors' edges or the source's.
    private func laneBounds(of clip: MediaClip) -> (lower: Double, upper: Double) {
        let others = clips(in: clip.lane).filter { $0.id != clip.id }
        let lower = others.map(\.range.end).filter { $0 <= clip.range.start + 1e-9 }.max() ?? 0
        let upper = others.map(\.range.start).filter { $0 >= clip.range.end - 1e-9 }.min() ?? sourceDuration
        return (max(0, lower), max(lower, min(sourceDuration, upper)))
    }

    /// `laneBounds`, also kept inside a movie's frames.
    private func clipBounds(of clip: MediaClip) -> (lower: Double, upper: Double) {
        var (lower, upper) = laneBounds(of: clip)
        if let item = mediaItem(clip.mediaID), item.isMovie {
            lower = max(lower, clip.sourceTime(atMedia: 0))
            upper = min(upper, clip.sourceTime(atMedia: item.duration))
        }
        return (lower, max(lower, upper))
    }

    /// Clamps clips into `full`, the source's new extent (see `adapt`).
    mutating func adaptClips(to full: TimeRange) {
        clips = clips.compactMap { clip in
            guard let range = clip.range.clamped(to: full), range.duration >= MediaClip.minimumDuration else { return nil }
            var clip = clip
            clip.offset = clip.mediaTime(atSource: range.start)
            clip.range = range
            return clip
        }
    }
}
