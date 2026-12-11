import AppCore
import CoreGraphics
import Foundation

/// Works out where each follow zoom looks (PRD ZM-3, ADR-49). The view moves
/// only once the pointer leaves the middle of it, glides toward it on a
/// critically damped spring, and never shows past the frame's edge. While
/// typing it holds on the place being typed in.
///
/// Pure. Run once per edit of the zooms; the compositor only interpolates
/// the result, so following costs nothing per frame.
public struct FollowCamera: Sendable {
    /// Path samples per second.
    public var rate: Double = 30
    /// Spring frequency, Hz: how briskly the view catches up.
    public var frequency: Double = 1.2
    /// The middle share of the view the pointer may move in without the
    /// view moving (the middle half).
    public var deadZone: Double = 0.5
    /// The path starts this early, so a zoom that is "full at start" (ZM-4)
    /// already looks the right way while it zooms in.
    public var lead: Double = 1

    public init() {}

    /// Paths for the enabled follow zooms. Empty without a pointer path.
    public func paths(
        for zooms: [ZoomSegment],
        pointer: PointerPath,
        typing: [RecordingSidecar.TimeSpan] = [],
        clicks: [RecordingSidecar.Click] = []
    ) -> ZoomPaths {
        guard !pointer.isEmpty else { return [:] }
        var paths: ZoomPaths = [:]
        for zoom in zooms where zoom.mode == .follow && zoom.isEnabled {
            paths[zoom.id] = path(for: zoom, pointer: pointer, typing: typing, clicks: clicks)
        }
        return paths
    }

    func path(
        for zoom: ZoomSegment,
        pointer: PointerPath,
        typing: [RecordingSidecar.TimeSpan],
        clicks: [RecordingSidecar.Click]
    ) -> ZoomPath {
        let side = 1 / zoom.scale
        let half = side / 2
        let bounds = half...(1 - half)
        let slack = side * deadZone / 2
        let step = 1 / rate
        let start = max(0, zoom.range.start - lead)
        let count = max(2, Int(((zoom.range.end - start) / step).rounded(.up)) + 1)
        let omega = 2 * Double.pi * frequency
        let substeps = 4
        let dt = step / Double(substeps)

        // Starts on the zoom's own area: for an automatic zoom, the middle of
        // the work it was made for.
        var center = Self.clamp(zoom.center, to: bounds)
        var velocity = CGVector.zero
        var centers: [CGPoint] = []
        centers.reserveCapacity(count)
        for index in 0..<count {
            let time = start + Double(index) * step
            if let target = target(at: time, pointer: pointer, typing: typing, clicks: clicks) {
                // Move only as far as needed to bring the target back inside
                // the dead zone.
                var desired = center
                if target.x > center.x + slack { desired.x = target.x - slack }
                if target.x < center.x - slack { desired.x = target.x + slack }
                if target.y > center.y + slack { desired.y = target.y - slack }
                if target.y < center.y - slack { desired.y = target.y + slack }
                desired = Self.clamp(desired, to: bounds)
                for _ in 0..<substeps {
                    let ax = omega * omega * Double(desired.x - center.x) - 2 * omega * Double(velocity.dx)
                    let ay = omega * omega * Double(desired.y - center.y) - 2 * omega * Double(velocity.dy)
                    velocity.dx += CGFloat(ax * dt)
                    velocity.dy += CGFloat(ay * dt)
                    center.x += velocity.dx * CGFloat(dt)
                    center.y += velocity.dy * CGFloat(dt)
                }
            }
            let clamped = Self.clamp(center, to: bounds)
            if clamped.x != center.x { velocity.dx = 0 }
            if clamped.y != center.y { velocity.dy = 0 }
            center = clamped
            centers.append(center)
        }
        return ZoomPath(start: start, step: step, centers: centers)
    }

    /// What the view should keep in sight at `time`: where the typing is
    /// while typing, else the pointer.
    func target(
        at time: Double,
        pointer: PointerPath,
        typing: [RecordingSidecar.TimeSpan],
        clicks: [RecordingSidecar.Click]
    ) -> CGPoint? {
        if let run = typing.first(where: { time >= $0.start && time <= $0.end + 0.3 }) {
            let click = clicks.last { $0.time <= run.start && $0.time >= run.start - 10 && !$0.isOnChrome }
            if let anchor = click?.location ?? pointer.location(at: run.start) { return anchor }
        }
        return pointer.location(at: time)
    }

    static func clamp(_ point: CGPoint, to bounds: ClosedRange<Double>) -> CGPoint {
        guard bounds.lowerBound <= bounds.upperBound else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: Double(point.x).clamped(to: bounds), y: Double(point.y).clamped(to: bounds))
    }
}
