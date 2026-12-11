import AppCore
import CoreGraphics
import Foundation
import Testing
@testable import VideoEditor

@Suite("Follow camera")
struct FollowCameraTests {
    private func zoom(_ start: Double, _ end: Double, center: CGPoint = CGPoint(x: 0.5, y: 0.5), scale: Double = 2) -> ZoomSegment {
        ZoomSegment(range: TimeRange(start: start, end: end), rect: ZoomSegment.rect(center: center, scale: scale), mode: .follow)
    }

    /// The pointer moving in a straight line, sampled at 60 Hz.
    private func line(from: CGPoint, to: CGPoint, start: Double, end: Double) -> [PointerPath.Sample] {
        let count = max(1, Int((end - start) * 60))
        return (0...count).map { index in
            let t = Double(index) / Double(count)
            return .init(time: start + (end - start) * t, location: CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
        }
    }

    @Test func pointerInsideTheMiddleDoesNotMoveTheView() throws {
        let pointer = PointerPath(samples: line(from: CGPoint(x: 0.45, y: 0.5), to: CGPoint(x: 0.55, y: 0.52), start: 1, end: 3))
        let segment = zoom(1, 4)
        let path = try #require(FollowCamera().paths(for: [segment], pointer: pointer)[segment.id])
        #expect(!path.centers.isEmpty)
        for center in path.centers {
            #expect(abs(center.x - 0.5) < 1e-9 && abs(center.y - 0.5) < 1e-9)
        }
    }

    @Test func theViewFollowsThePointerAndSettles() throws {
        let pointer = PointerPath(samples: line(from: CGPoint(x: 0.5, y: 0.5), to: CGPoint(x: 0.7, y: 0.5), start: 1, end: 1.5))
        let segment = zoom(1, 6)
        let path = try #require(FollowCamera().paths(for: [segment], pointer: pointer)[segment.id])
        let early = try #require(path.center(at: 1.4))
        let late = try #require(path.center(at: 5.5))
        // It lags (a spring), then brings the pointer back to the edge of the
        // middle half of the view: 0.7 − 0.125.
        #expect(early.x < late.x)
        #expect(abs(late.x - 0.575) < 0.01)
        #expect(abs(late.y - 0.5) < 1e-9)
        // Smooth: no sample jumps, and it never overshoots.
        for (a, b) in zip(path.centers, path.centers.dropFirst()) {
            #expect(abs(b.x - a.x) < 0.02)
        }
        #expect(path.centers.allSatisfy { $0.x <= 0.575 + 1e-3 })
    }

    @Test func theViewNeverShowsPastTheFrame() throws {
        let pointer = PointerPath(samples: line(from: CGPoint(x: 0.5, y: 0.5), to: CGPoint(x: 1.05, y: -0.05), start: 1, end: 2))
        let segment = zoom(1, 5, scale: 2)
        let path = try #require(FollowCamera().paths(for: [segment], pointer: pointer)[segment.id])
        for center in path.centers {
            #expect(center.x <= 0.75 + 1e-9 && center.y >= 0.25 - 1e-9)
        }
        let track = ZoomTrack(zooms: [segment], settings: .standard, paths: [segment.id: path])
        for t in stride(from: 0.0, through: 5.5, by: 0.05) {
            let rect = track.transform(at: t).visibleRect
            #expect(rect.minX >= -1e-9 && rect.maxX <= 1 + 1e-9 && rect.minY >= -1e-9 && rect.maxY <= 1 + 1e-9)
        }
        // Fully in, it looks where the path says.
        let inside = track.transform(at: 4).visibleRect
        #expect(abs(inside.midX - 0.75) < 0.01 && abs(inside.width - 0.5) < 1e-9)
    }

    @Test func whileTypingTheViewHoldsOnTheField() throws {
        // The field is clicked at 0.3, then the pointer wanders right while typing.
        var samples = line(from: CGPoint(x: 0.3, y: 0.5), to: CGPoint(x: 0.3, y: 0.5), start: 1, end: 2)
        samples += line(from: CGPoint(x: 0.3, y: 0.5), to: CGPoint(x: 0.9, y: 0.5), start: 2.1, end: 2.5)
        let pointer = PointerPath(samples: samples)
        let segment = zoom(1, 6, center: CGPoint(x: 0.3, y: 0.5))
        let clicks = [RecordingSidecar.Click(time: 1.9, location: CGPoint(x: 0.3, y: 0.5), context: .content)]
        let typing = [RecordingSidecar.TimeSpan(start: 2, end: 5)]
        let held = try #require(FollowCamera().paths(for: [segment], pointer: pointer, typing: typing, clicks: clicks)[segment.id])
        #expect(abs((held.center(at: 4.5)?.x ?? 0) - 0.3) < 0.01)
        // Without typing it would have followed.
        let free = try #require(FollowCamera().paths(for: [segment], pointer: pointer)[segment.id])
        #expect((free.center(at: 4.5)?.x ?? 0) > 0.6)
    }

    @Test func fixedAndTurnedOffZoomsGetNoPath() {
        let pointer = PointerPath(samples: [.init(time: 0, location: .zero)])
        var fixed = zoom(0, 2)
        fixed.mode = .fixed
        var off = zoom(3, 5)
        off.isEnabled = false
        #expect(FollowCamera().paths(for: [fixed, off], pointer: pointer).isEmpty)
        #expect(FollowCamera().paths(for: [zoom(0, 2)], pointer: .empty).isEmpty)
    }

    @Test func zoomsWithoutAPathStayOnTheirArea() {
        let segment = zoom(0, 4, center: CGPoint(x: 0.3, y: 0.3))
        let track = ZoomTrack(zooms: [segment], settings: .standard)
        #expect(track.targetRect(of: segment, at: 2) == ZoomMath.clampInsideFrame(segment.rect))
        var fixed = segment
        fixed.mode = .fixed
        let path = ZoomPath(start: 0, step: 1, centers: [CGPoint(x: 0.7, y: 0.7)])
        #expect(ZoomTrack(zooms: [fixed], settings: .standard, paths: [fixed.id: path]).targetRect(of: fixed, at: 2)
                == ZoomMath.clampInsideFrame(fixed.rect))
    }
}

@Suite("Zoom timing")
struct ZoomTimingTests {
    private let segment = ZoomSegment(range: TimeRange(start: 2, end: 6), rect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))

    @Test func smootherstepStartsAndStopsGently() {
        #expect(ZoomMath.smootherstep(0) == 0)
        #expect(ZoomMath.smootherstep(1) == 1)
        #expect(ZoomMath.smootherstep(-1) == 0 && ZoomMath.smootherstep(2) == 1)
        for x in stride(from: 0.0, through: 1, by: 0.05) {
            #expect(abs(ZoomMath.smootherstep(x) + ZoomMath.smootherstep(1 - x) - 1) < 1e-12)
        }
        // Barely moving at the ends.
        #expect(ZoomMath.smootherstep(0.01) < 1e-4)
    }

    @Test func standardZoomsInInAboutHalfASecondAndOutSlower() {
        let track = ZoomTrack(zooms: [segment], settings: .standard)
        #expect(track.progress(of: segment, at: 2) == 0)
        #expect(abs(track.progress(of: segment, at: 2.2) - 0.5) < 1e-9)
        #expect(track.progress(of: segment, at: 2.4) > 1 - 1e-9)
        #expect(track.progress(of: segment, at: 4) == 1)
        #expect(track.progress(of: segment, at: 5.4) > 1 - 1e-9)
        #expect(abs(track.progress(of: segment, at: 5.7) - 0.5) < 1e-9)
        #expect(track.progress(of: segment, at: 6) == 0)
        let calm = ZoomTrack(zooms: [segment], settings: ZoomSettings(animation: .calm))
        #expect(calm.progress(of: segment, at: 2.4) < 0.99)
        let quick = ZoomTrack(zooms: [segment], settings: ZoomSettings(animation: .quick))
        #expect(quick.progress(of: segment, at: 2.25) > 1 - 1e-9)
    }

    @Test func fullAtStartZoomsInBeforeTheZoomBegins() {
        let track = ZoomTrack(zooms: [segment], settings: ZoomSettings(startsFull: true))
        #expect(track.progress(of: segment, at: 1.5) == 0)
        #expect(track.progress(of: segment, at: 1.8) > 0)
        #expect(track.progress(of: segment, at: 2) > 1 - 1e-9)
    }

    @Test func instantZoomsJump() {
        var instant = segment
        instant.isInstant = true
        let track = ZoomTrack(zooms: [instant], settings: .standard)
        #expect(track.progress(of: instant, at: 1.99) == 0)
        #expect(track.progress(of: instant, at: 2) == 1)
        #expect(track.progress(of: instant, at: 5.99) == 1)
        #expect(track.progress(of: instant, at: 6) == 0)
    }

    @Test func turnedOffZoomsDontShow() {
        var off = segment
        off.isEnabled = false
        let track = ZoomTrack(zooms: [off], settings: .standard)
        #expect(track.progress(of: off, at: 4) == 0)
        #expect(track.transform(at: 4) == .identity)
        #expect(track.isEmpty)
    }

    @Test func shortZoomsShareTheirLengthBetweenTheEases() {
        let short = ZoomSegment(range: TimeRange(start: 0, end: 0.5), rect: segment.rect)
        let track = ZoomTrack(zooms: [short], settings: .standard)
        var peak = 0.0
        for t in stride(from: 0.0, through: 0.5, by: 0.01) { peak = max(peak, track.progress(of: short, at: t)) }
        #expect(peak > 0.95)
        #expect(track.progress(of: short, at: 0.49) < 0.1)
    }

    @Test func projectsWithoutSettingsEaseTheOldWay() {
        let legacy = ZoomTrack(zooms: [segment])
        #expect(legacy.progress(of: segment, at: 2.25) == ZoomMath.ease(0.5))
        #expect(ZoomMath.progress(of: segment, at: 2.25) == legacy.progress(of: segment, at: 2.25))
        #expect(ZoomMath.transform(at: 3, zooms: [segment]) == legacy.transform(at: 3))
    }
}
