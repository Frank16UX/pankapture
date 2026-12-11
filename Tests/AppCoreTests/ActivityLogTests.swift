import CoreGraphics
import Foundation
import Testing
@testable import AppCore

@Suite("Activity log")
struct ActivityLogTests {
    @Test func versionOneSidecarsStillDecode() throws {
        let json = """
        {"version":1,"videoSize":[1920,1080],"duration":12.5,
         "clicks":[{"time":2,"location":[0.25,0.5],"isRightClick":false}]}
        """
        let sidecar = try JSONDecoder().decode(RecordingSidecar.self, from: Data(json.utf8))
        #expect(!sidecar.hasActivityLog)
        #expect(sidecar.clicks.count == 1)
        #expect(sidecar.clicks[0].context == nil)
        #expect(!sidecar.clicks[0].isOnChrome)
        #expect(!sidecar.clicks[0].onlyActivates)
        #expect(sidecar.typing.isEmpty && sidecar.scrolls.isEmpty && sidecar.drags.isEmpty && sidecar.appSwitches.isEmpty)
    }

    @Test func versionTwoRoundTrips() throws {
        let sidecar = RecordingSidecar(
            videoSize: CGSize(width: 100, height: 50),
            duration: 10,
            clicks: [RecordingSidecar.Click(time: 1, location: CGPoint(x: 0.5, y: 0.01), context: .menuBar, switchedApp: false, raisedWindow: false)],
            typing: [.init(start: 2, end: 3)],
            scrolls: [.init(start: 4, end: 5, location: CGPoint(x: 0.5, y: 0.5), distance: 300)],
            drags: [.init(start: 6, end: 7, from: .zero, to: CGPoint(x: 0.2, y: 0.2), bounds: CGRect(x: 0, y: 0, width: 0.2, height: 0.2))],
            appSwitches: [.init(time: 8, bundleID: "com.example.app")]
        )
        let decoded = try JSONDecoder().decode(RecordingSidecar.self, from: JSONEncoder().encode(sidecar))
        #expect(decoded == sidecar)
        #expect(decoded.hasActivityLog)
        #expect(decoded.clicks[0].isOnChrome)
    }

    @Test func pointerPathRoundTripsThroughItsFile() {
        let path = PointerPath(samples: [
            .init(time: 0.5, location: CGPoint(x: 0.1, y: 0.2)),
            .init(time: 0.25, location: CGPoint(x: 0, y: 0)),
            .init(time: 1, location: CGPoint(x: 1.05, y: -0.05)),
        ])
        #expect(path.samples.map(\.time) == [0.25, 0.5, 1]) // sorted
        let data = path.encoded
        #expect(data.count == 36)
        let decoded = PointerPath(encoded: data + Data([1, 2])) // a partial triple is ignored
        #expect(decoded.samples.count == 3)
        for (a, b) in zip(decoded.samples, path.samples) {
            #expect(abs(a.time - b.time) < 1e-6)
            #expect(abs(a.location.x - b.location.x) < 1e-6)
            #expect(abs(a.location.y - b.location.y) < 1e-6)
        }
    }

    @Test func pointerLocationInterpolatesAndHoldsAcrossRests() throws {
        let path = PointerPath(samples: [
            .init(time: 1, location: CGPoint(x: 0, y: 0)),
            .init(time: 1.1, location: CGPoint(x: 0.2, y: 0.4)),
            .init(time: 3, location: CGPoint(x: 0.8, y: 0.8)),
        ])
        #expect(path.location(at: 0) == CGPoint(x: 0, y: 0))
        let mid = try #require(path.location(at: 1.05))
        #expect(abs(mid.x - 0.1) < 1e-9 && abs(mid.y - 0.2) < 1e-9)
        // 1.1 → 3 is a long gap: the pointer rested, then jumped.
        #expect(path.location(at: 2) == CGPoint(x: 0.2, y: 0.4))
        #expect(path.location(at: 9) == CGPoint(x: 0.8, y: 0.8))
        #expect(PointerPath.empty.location(at: 1) == nil)
        #expect(path.samples(in: 1...1.1).count == 2)
        #expect(abs(path.distance(in: 1...1.1) - hypot(0.2, 0.4)) < 1e-9)
    }

    @Test func keyDownsBecomeTypingRuns() {
        let runs = ActivityAssembler.typingRuns(keyTimes: [5, 1, 1.5, 2.6, 9, 9.3])
        #expect(runs == [.init(start: 1, end: 2.6), .init(start: 5, end: 5), .init(start: 9, end: 9.3)])
    }

    @Test func scrollEventsBecomeRunsWhereTheyStarted() {
        let runs = ActivityAssembler.scrollRuns([
            .init(time: 1, location: CGPoint(x: 0.5, y: 0.5), distance: 10),
            .init(time: 1.2, location: CGPoint(x: 0.6, y: 0.6), distance: 20),
            .init(time: 3, location: CGPoint(x: 0.1, y: 0.1), distance: 5),
        ])
        #expect(runs.count == 2)
        #expect(runs[0].start == 1 && runs[0].end == 1.2 && runs[0].distance == 30)
        #expect(runs[0].location == CGPoint(x: 0.5, y: 0.5))
        #expect(runs[1].distance == 5)
    }

    @Test func clicksThatBringAnotherAppForwardAreMarked() {
        let clicks = [
            RecordingSidecar.Click(time: 1, location: .zero, context: .content),
            RecordingSidecar.Click(time: 5, location: .zero, context: .content),
        ]
        let marked = ActivityAssembler.markingAppSwitches(clicks, switches: [.init(time: 1.2, bundleID: "a"), .init(time: 8, bundleID: "b")])
        #expect(marked[0].switchedApp == true)
        #expect(marked[1].switchedApp == false)
        #expect(marked[0].onlyActivates)
    }
}
