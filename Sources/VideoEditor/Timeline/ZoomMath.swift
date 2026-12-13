import CoreGraphics
import Foundation

/// The visible part of the source frame at one moment.
public struct ZoomTransform: Equatable, Sendable {
    /// Normalized, top-left origin. `(0, 0, 1, 1)` means "no zoom".
    public var visibleRect: CGRect

    public static let identity = ZoomTransform(visibleRect: CGRect(x: 0, y: 0, width: 1, height: 1))

    public var scale: Double {
        let side = max(visibleRect.width, visibleRect.height)
        return side > 0 ? 1 / side : 1
    }

    public var isIdentity: Bool { abs(scale - 1) < 1e-9 }
}

/// Zoom & pan evaluation (VE-4). Pure; called per frame by the compositor.
public enum ZoomMath {
    public static let fullFrame = CGRect(x: 0, y: 0, width: 1, height: 1)

    /// Ease-in-out (cubic): slow start, slow finish, symmetric.
    public static func ease(_ x: Double) -> Double {
        let x = x.clamped(to: 0...1)
        return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }

    /// Smootherstep: zero speed *and* acceleration at both ends, so zooms
    /// start and stop gently (ADR-49).
    public static func smootherstep(_ x: Double) -> Double {
        let x = x.clamped(to: 0...1)
        return x * x * x * (x * (x * 6 - 15) + 10)
    }

    /// 0 outside the segment, eases up to 1 over `easeDuration`, holds, and
    /// eases back to 0 by the end. Segments shorter than two eases peak lower
    /// but stay continuous. How projects saved before smart zoom animate
    /// (`ZoomTrack` with no settings).
    public static func progress(of zoom: ZoomSegment, at time: Double) -> Double {
        ZoomTrack(zooms: [zoom]).progress(of: zoom, at: time)
    }

    /// Square (in normalized units) version of `rect`, at most the full frame,
    /// shifted so it lies entirely inside the frame.
    public static func clampInsideFrame(_ rect: CGRect) -> CGRect {
        var side = max(rect.width, rect.height)
        if !side.isFinite || side <= 0 { side = 1 }
        side = min(side, 1)
        let centerX = rect.isNull ? 0.5 : rect.midX
        let centerY = rect.isNull ? 0.5 : rect.midY
        let x = (centerX - side / 2).clamped(to: 0...(1 - side))
        let y = (centerY - side / 2).clamped(to: 0...(1 - side))
        return CGRect(x: x, y: y, width: side, height: side)
    }

    /// Linear interpolation between the full frame and `target`. Both are
    /// inside the frame, so every intermediate rect is too (convexity).
    public static func interpolate(to target: CGRect, progress: Double) -> CGRect {
        let p = CGFloat(progress.clamped(to: 0...1))
        let from = fullFrame
        return CGRect(
            x: from.minX + (target.minX - from.minX) * p,
            y: from.minY + (target.minY - from.minY) * p,
            width: from.width + (target.width - from.width) * p,
            height: from.height + (target.height - from.height) * p
        )
    }

    /// The zoom at source `time`. Where zooms overlap, the most zoomed-in
    /// (highest progress) wins; ties go to the later segment.
    public static func transform(at time: Double, zooms: [ZoomSegment]) -> ZoomTransform {
        ZoomTrack(zooms: zooms).transform(at: time)
    }

    /// The zoom in effect at `time` and how far in it is (> 0), or `nil`.
    public static func active(at time: Double, zooms: [ZoomSegment]) -> (zoom: ZoomSegment, progress: Double)? {
        ZoomTrack(zooms: zooms).active(at: time)
    }

    /// Full-frame zoom: the part of the **canvas** (pixels, bottom-left
    /// origin) to show at `time`, for a camera that moves over the whole
    /// frame, background included. At full zoom the zoomed area of the video
    /// fills the canvas (widened to the canvas' aspect ratio when the shapes
    /// differ). `nil` when no zoom is active.
    public static func canvasVisibleRect(at time: Double, zooms: [ZoomSegment], canvas: CGSize, videoRect: CGRect) -> CGRect? {
        ZoomTrack(zooms: zooms).canvasVisibleRect(at: time, canvas: canvas, videoRect: videoRect)
    }

    /// `canvasVisibleRect` for a zoomed area `target` (normalized, top-left)
    /// that is `progress` of the way in.
    static func canvasVisibleRect(target: CGRect, progress: Double, canvas: CGSize, videoRect: CGRect) -> CGRect {
        let zoomed = CGRect(
            x: videoRect.minX + target.minX * videoRect.width,
            y: videoRect.minY + (1 - target.maxY) * videoRect.height,
            width: target.width * videoRect.width,
            height: target.height * videoRect.height
        )
        let aspect = canvas.width / canvas.height
        let width = min(canvas.width, max(zoomed.width, zoomed.height * aspect))
        let height = width / aspect
        let fitted = CGRect(
            x: (zoomed.midX - width / 2).clamped(to: 0...(canvas.width - width)),
            y: (zoomed.midY - height / 2).clamped(to: 0...(canvas.height - height)),
            width: width,
            height: height
        )
        let full = CGRect(origin: .zero, size: canvas)
        let p = CGFloat(progress.clamped(to: 0...1))
        return CGRect(
            x: full.minX + (fitted.minX - full.minX) * p,
            y: full.minY + (fitted.minY - full.minY) * p,
            width: full.width + (fitted.width - full.width) * p,
            height: full.height + (fitted.height - full.height) * p
        )
    }
}

/// Where a follow zoom looks over time (ADR-49): the view's center, sampled
/// at a fixed rate from `start`. Computed once per edit by `FollowCamera` and
/// only interpolated per frame.
public struct ZoomPath: Equatable, Sendable {
    /// Source seconds of the first sample.
    public var start: Double
    /// Seconds between samples.
    public var step: Double
    /// Normalized, top-left origin, already kept inside the frame.
    public var centers: [CGPoint]

    public init(start: Double, step: Double, centers: [CGPoint]) {
        self.start = start
        self.step = step
        self.centers = centers
    }

    /// Interpolated; held before the first sample and after the last.
    public func center(at time: Double) -> CGPoint? {
        guard let first = centers.first, let last = centers.last, step > 0 else { return nil }
        let position = (time - start) / step
        if position <= 0 { return first }
        if position >= Double(centers.count - 1) { return last }
        let index = Int(position)
        let t = CGFloat(position - Double(index))
        let a = centers[index]
        let b = centers[index + 1]
        return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }
}

/// Follow paths by zoom ID.
public typealias ZoomPaths = [ZoomSegment.ID: ZoomPath]

/// A project's zooms as the renderer sees them (PRD VE-4, ZM-3, ZM-4): which
/// zoom is in effect when, how far in it is, and where it looks.
public struct ZoomTrack: Equatable, Sendable {
    public var zooms: [ZoomSegment]
    /// `nil`: projects saved before smart zoom, which ease each zoom by its
    /// own `easeDuration`, symmetrically, with a cubic curve.
    public var settings: ZoomSettings?
    public var paths: ZoomPaths

    public init(zooms: [ZoomSegment], settings: ZoomSettings? = nil, paths: ZoomPaths = [:]) {
        self.zooms = zooms
        self.settings = settings
        self.paths = paths
    }

    /// 0 outside the zoom (and for one turned off), 1 when fully in.
    public func progress(of zoom: ZoomSegment, at time: Double) -> Double {
        let range = zoom.range
        guard zoom.isEnabled, range.duration > 0 else { return 0 }
        if zoom.isInstant { return time >= range.start && time < range.end ? 1 : 0 }
        guard let settings else {
            guard time > range.start, time < range.end else { return 0 }
            let ease = max(1e-3, min(zoom.easeDuration, range.duration / 2))
            return ZoomMath.ease(min(1, (time - range.start) / ease, (range.end - time) / ease))
        }
        var easeIn = settings.animation.easeIn
        var easeOut = settings.animation.easeOut
        // "Full at start": the zoom-in finishes as the zoom begins.
        let rampStart = settings.startsFull ? range.start - easeIn : range.start
        guard time > rampStart, time < range.end else { return 0 }
        // A zoom too short for both eases shares its length between them.
        let available = range.end - rampStart
        if easeIn + easeOut > available {
            let share = available / (easeIn + easeOut)
            easeIn *= share
            easeOut *= share
        }
        let rampIn = (time - rampStart) / max(1e-3, easeIn)
        let rampOut = (range.end - time) / max(1e-3, easeOut)
        return ZoomMath.smootherstep(min(1, rampIn, rampOut))
    }

    /// The zoom in effect at `time` and how far in it is (> 0), or `nil`.
    /// Where zooms overlap, the most zoomed-in wins; ties go to the later one.
    public func active(at time: Double) -> (zoom: ZoomSegment, progress: Double)? {
        var best: (zoom: ZoomSegment, progress: Double)?
        for zoom in zooms {
            let p = progress(of: zoom, at: time)
            if p > 0, p >= (best?.progress ?? 0) { best = (zoom, p) }
        }
        return best
    }

    /// Where `zoom` looks at `time` when fully in: its own area, or (follow
    /// zooms with a path) the area around the camera path.
    public func targetRect(of zoom: ZoomSegment, at time: Double) -> CGRect {
        guard zoom.mode == .follow, let center = paths[zoom.id]?.center(at: time) else {
            return ZoomMath.clampInsideFrame(zoom.rect)
        }
        return ZoomSegment.rect(center: center, scale: zoom.scale)
    }

    public func transform(at time: Double) -> ZoomTransform {
        guard let (zoom, progress) = active(at: time) else { return .identity }
        return ZoomTransform(visibleRect: ZoomMath.interpolate(to: targetRect(of: zoom, at: time), progress: progress))
    }

    /// See `ZoomMath.canvasVisibleRect`.
    public func canvasVisibleRect(at time: Double, canvas: CGSize, videoRect: CGRect) -> CGRect? {
        guard canvas.width > 0, canvas.height > 0, let (zoom, progress) = active(at: time) else { return nil }
        return ZoomMath.canvasVisibleRect(target: targetRect(of: zoom, at: time), progress: progress, canvas: canvas, videoRect: videoRect)
    }

    /// Whether any zoom would show.
    public var isEmpty: Bool { !zooms.contains(where: \.isEnabled) }
}
