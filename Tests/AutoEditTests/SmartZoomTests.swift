import AppCore
import CoreGraphics
import Foundation
import Testing
@testable import AutoEdit

@Suite("Smart zoom")
struct SmartZoomTests {
    private func click(_ time: Double, _ x: Double, _ y: Double, _ context: RecordingSidecar.ClickContext? = .content,
                       switched: Bool = false, raised: Bool = false) -> RecordingSidecar.Click {
        RecordingSidecar.Click(time: time, location: CGPoint(x: x, y: y), context: context, switchedApp: switched, raisedWindow: raised)
    }

    private func sidecar(
        clicks: [RecordingSidecar.Click] = [],
        typing: [RecordingSidecar.TimeSpan] = [],
        scrolls: [RecordingSidecar.Scroll] = [],
        drags: [RecordingSidecar.Drag] = [],
        switches: [RecordingSidecar.AppSwitch] = [],
        version: Int = RecordingSidecar.currentVersion
    ) -> RecordingSidecar {
        RecordingSidecar(version: version, videoSize: CGSize(width: 1920, height: 1080), duration: 60, clicks: clicks,
                         typing: typing, scrolls: scrolls, drags: drags, appSwitches: switches)
    }

    private func suggest(_ sidecar: RecordingSidecar, pointer: PointerPath = .empty, change: [Double?] = [],
                         sensitivity: ZoomSensitivity = .balanced, scale: Double = 2) -> [ZoomSuggestion] {
        SmartZoomSuggester(sensitivity: sensitivity, scale: scale)
            .suggest(ZoomActivity(sidecar: sidecar, pointer: pointer, clickChange: change), sourceDuration: 60)
    }

    private func sessionCount(_ sidecar: RecordingSidecar, sensitivity: ZoomSensitivity = .balanced) -> Int {
        let suggester = SmartZoomSuggester(sensitivity: sensitivity)
        let events = suggester.events(ZoomActivity(sidecar: sidecar), sourceDuration: 60)
        return suggester.sessions(events, breaks: suggester.breaks(sidecar)).count
    }

    @Test func clicksOnChromeAndClicksThatOnlyActivateAreIgnored() {
        let zooms = suggest(sidecar(clicks: [
            click(2, 0.5, 0.01, .menuBar),
            click(8, 0.5, 0.97, .dock),
            click(14, 0.4, 0.2, .titleBar),
            click(20, 0.4, 0.4, switched: true),
            click(26, 0.6, 0.6, raised: true),
        ]))
        #expect(zooms.isEmpty)
    }

    @Test func aRunOfWorkInOneAreaIsOneZoom() throws {
        let zooms = suggest(sidecar(clicks: [click(5, 0.30, 0.40), click(6.5, 0.36, 0.44), click(8.8, 0.32, 0.38)]))
        #expect(zooms.count == 1)
        let zoom = try #require(zooms.first)
        #expect(abs(zoom.range.start - 4.5) < 1e-9)  // 0.5 s before the first click
        #expect(abs(zoom.range.end - 10) < 1e-9)     // 1.2 s after the last
        #expect(abs(zoom.center.x - 0.33) < 1e-6)
        #expect(abs(zoom.center.y - 0.41) < 1e-6)
        #expect(zoom.scale == 2)
    }

    @Test func workFarApartInTimeOrSpaceGetsSeparateZooms() {
        // 7 s apart: two zooms.
        #expect(suggest(sidecar(clicks: [click(5, 0.3, 0.3), click(12, 0.3, 0.3)])).count == 2)
        // 3 s apart in one place: one stretch of work.
        #expect(suggest(sidecar(clicks: [click(5, 0.3, 0.3), click(8, 0.32, 0.3)]), scale: 3).count == 1)
        // 3 s apart across the screen, wider than twice a 3× view: two.
        #expect(suggest(sidecar(clicks: [click(5, 0.05, 0.1), click(8, 0.95, 0.9)]), scale: 3).count == 2)
    }

    @Test func neighboursLessThanASecondApartMerge() throws {
        // A switch of apps splits the work, but the two zooms nearly touch:
        // one zoom that pans instead of zooming out and back in.
        let zooms = suggest(sidecar(clicks: [click(5, 0.2, 0.3), click(7, 0.6, 0.3)], switches: [.init(time: 6, bundleID: "a")]))
        let zoom = try #require(zooms.first)
        #expect(zooms.count == 1)
        #expect(abs(zoom.range.start - 4.5) < 1e-9 && abs(zoom.range.end - 8.2) < 1e-9)
        #expect(abs(zoom.center.x - 0.4) < 1e-6)
    }

    @Test func zoomsAreAtLeastTheMinimumAndStayInTheRecording() {
        let zooms = suggest(sidecar(clicks: [click(0.1, 0.5, 0.5), click(59.9, 0.5, 0.5)]))
        #expect(zooms.count == 2)
        guard zooms.count == 2 else { return }
        #expect(zooms[0].range.start == 0)
        #expect(zooms[0].range.duration >= 1.5)
        #expect(zooms[1].range.end == 60)
        #expect(zooms[1].range.duration >= 1.5)
    }

    @Test func aClickOnTheWaySomewhereElseIsIgnored() {
        let moving = PointerPath(samples: [
            .init(time: 5, location: CGPoint(x: 0.2, y: 0.2)),
            .init(time: 5.2, location: CGPoint(x: 0.5, y: 0.4)),
            .init(time: 5.4, location: CGPoint(x: 0.8, y: 0.6)),
        ])
        #expect(suggest(sidecar(clicks: [click(5, 0.2, 0.2)]), pointer: moving).isEmpty)
        let still = PointerPath(samples: [.init(time: 5, location: CGPoint(x: 0.2, y: 0.2)), .init(time: 5.5, location: CGPoint(x: 0.22, y: 0.2))])
        #expect(suggest(sidecar(clicks: [click(5, 0.2, 0.2)]), pointer: still).count == 1)
    }

    @Test func typingZoomsWhereTheFieldWasClicked() throws {
        let zooms = suggest(sidecar(clicks: [click(3, 0.7, 0.2, .titleBar), click(9, 0.25, 0.6)], typing: [.init(start: 10, end: 14)]))
        let zoom = try #require(zooms.first)
        #expect(zooms.count == 1)
        #expect(abs(zoom.range.start - 8.5) < 1e-9)
        #expect(abs(zoom.range.end - 14.8) < 1e-9) // 0.8 s after typing
        #expect(abs(zoom.center.x - 0.25) < 1e-6)
        #expect(abs(zoom.center.y - 0.6) < 1e-6)
        // Without a click, where the pointer was.
        let pointer = PointerPath(samples: [.init(time: 0, location: CGPoint(x: 0.7, y: 0.7))])
        #expect(suggest(sidecar(typing: [.init(start: 10, end: 14)]), pointer: pointer).first?.center == CGPoint(x: 0.7, y: 0.7))
        // A key or two isn't typing worth zooming on.
        #expect(suggest(sidecar(typing: [.init(start: 10, end: 10.3)])).isEmpty)
    }

    @Test func dragsCountUnlessTooBigToShow() {
        let drag = RecordingSidecar.Drag(start: 5, end: 6, from: CGPoint(x: 0.3, y: 0.3), to: CGPoint(x: 0.4, y: 0.35),
                                         bounds: CGRect(x: 0.3, y: 0.3, width: 0.1, height: 0.05))
        #expect(suggest(sidecar(drags: [drag])).count == 1)
        let across = RecordingSidecar.Drag(start: 5, end: 6, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0.9, y: 0.9),
                                           bounds: CGRect(x: 0, y: 0, width: 0.9, height: 0.9))
        #expect(suggest(sidecar(drags: [across]), scale: 3).isEmpty)
    }

    @Test func switchingAppsOrScrollingFarBreaksAStretchOfWork() {
        let clicks = [click(5, 0.3, 0.3), click(7, 0.32, 0.3)]
        #expect(sessionCount(sidecar(clicks: clicks)) == 1)
        #expect(sessionCount(sidecar(clicks: clicks, switches: [.init(time: 6, bundleID: "a")])) == 2)
        // Far, or long, scrolling moves on; a nudge doesn't.
        #expect(sessionCount(sidecar(clicks: clicks, scrolls: [.init(start: 5.5, end: 6, location: .zero, distance: 2000)])) == 2)
        #expect(sessionCount(sidecar(clicks: clicks, scrolls: [.init(start: 5.2, end: 6.9, location: .zero, distance: 100)])) == 2)
        #expect(sessionCount(sidecar(clicks: clicks, scrolls: [.init(start: 5.5, end: 6, location: .zero, distance: 100)])) == 1)
        // End to end: two zooms when the break leaves room between them.
        let apart = [click(5, 0.3, 0.3), click(8, 0.32, 0.3)]
        #expect(suggest(sidecar(clicks: apart)).count == 1)
        #expect(suggest(sidecar(clicks: apart, switches: [.init(time: 6.5, bundleID: "a")])).count == 2)
    }

    @Test func olderRecordingsKeepOnlyClicksThatChangedTheScreen() {
        let old = sidecar(clicks: [click(5, 0.3, 0.3, nil), click(20, 0.6, 0.6, nil)], version: 1)
        #expect(suggest(old).count == 2) // nothing measured: today's behavior
        let measured = suggest(old, change: [0.2, 0.001])
        #expect(measured.count == 1)
        #expect(measured.first.map { $0.range.contains(5) } == true)
    }

    @Test func sensitivity() {
        let one = sidecar(clicks: [click(5, 0.3, 0.3)])
        #expect(suggest(one, sensitivity: .fewer).isEmpty)
        #expect(suggest(one, sensitivity: .balanced).count == 1)
        // A click that changed nothing nearby is weak evidence.
        #expect(suggest(one, change: [0], sensitivity: .balanced).isEmpty)
        #expect(suggest(one, change: [0], sensitivity: .more).count == 1)
        // …and one that changed something counts for more.
        #expect(suggest(one, change: [0.3], sensitivity: .fewer).isEmpty)
        #expect(suggest(sidecar(clicks: [click(5, 0.3, 0.3), click(6, 0.3, 0.3)]), change: [0.3, 0.3], sensitivity: .fewer).count == 1)
        // Two clicks 4.5 s apart join only at More.
        let two = sidecar(clicks: [click(5, 0.3, 0.3), click(9.5, 0.3, 0.3)])
        #expect(sessionCount(two, sensitivity: .more) == 1)
        #expect(sessionCount(two, sensitivity: .balanced) == 2)
    }

    @Test func fifteenMinutesOfActivityIsFast() {
        var clicks: [RecordingSidecar.Click] = []
        var samples: [PointerPath.Sample] = []
        for index in 0..<2000 {
            clicks.append(click(Double(index) * 0.45, Double(index % 7) / 7, Double(index % 5) / 5))
        }
        for index in 0..<54_000 {
            samples.append(.init(time: Double(index) / 60, location: CGPoint(x: Double(index % 600) / 600, y: 0.5)))
        }
        let typing = stride(from: 3.0, to: 900, by: 20).map { RecordingSidecar.TimeSpan(start: $0, end: $0 + 4) }
        let activity = ZoomActivity(
            sidecar: RecordingSidecar(videoSize: .zero, duration: 900, clicks: clicks, typing: typing),
            pointer: PointerPath(samples: samples)
        )
        let elapsed = ContinuousClock().measure { _ = SmartZoomSuggester().suggest(activity, sourceDuration: 900) }
        #expect(elapsed < .seconds(1)) // PRD §6.1
    }
}

@Suite("Click change probe")
struct ClickChangeProbeTests {
    @Test func onlyTheAreaAroundTheClickCounts() {
        let width = 20
        let height = 10
        let before = [UInt8](repeating: 0, count: width * height)
        var after = before
        // Change the top-left quarter.
        for y in 0..<5 { for x in 0..<10 { after[y * width + x] = 255 } }
        let near = ClickChangeProbe.changedFraction(before, after, width: width, height: height, around: CGPoint(x: 0.25, y: 0.25))
        let far = ClickChangeProbe.changedFraction(before, after, width: width, height: height, around: CGPoint(x: 0.8, y: 0.8))
        #expect(near > 0.9)
        #expect(far == 0)
        #expect(near >= ClickChangeProbe.changeThreshold && far < ClickChangeProbe.changeThreshold)
        // Frames that don't match are unknown, not changed.
        #expect(ClickChangeProbe.changedFraction(before, [], width: width, height: height, around: .zero) == 0)
    }
}
