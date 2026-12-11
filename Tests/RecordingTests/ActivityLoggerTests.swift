import AppCore
import CoreGraphics
import CoreMedia
import Testing
@testable import Recording

@Suite("Click context")
struct ClickContextTests {
    private typealias Window = ClickContextClassifier.Window

    private func window(_ number: Int, pid: pid_t = 10, bundle: String? = "com.example.app", layer: Int = 0,
                        _ bounds: CGRect, capturable: Bool = true) -> Window {
        Window(number: number, ownerPID: pid, ownerBundleID: bundle, layer: layer, bounds: bounds, isCapturable: capturable, alpha: 1)
    }

    private var screen: [Window] {
        [
            window(1, pid: 1, bundle: nil, layer: 25, CGRect(x: 1200, y: 0, width: 30, height: 24)),
            window(2, pid: 1, bundle: nil, layer: 24, CGRect(x: 0, y: 0, width: 1440, height: 24)),
            window(3, pid: 2, bundle: ClickContextClassifier.dockBundleID, layer: 20, CGRect(x: 300, y: 830, width: 800, height: 70)),
            window(4, CGRect(x: 100, y: 100, width: 600, height: 400)),
            window(5, pid: 11, bundle: "com.example.other", CGRect(x: 400, y: 300, width: 600, height: 400)),
            window(6, pid: 12, bundle: "com.franklinperez.Pankapture", layer: 3, CGRect(x: 1000, y: 800, width: 200, height: 40), capturable: false),
        ]
    }

    @Test func menuBarAndStatusItems() {
        #expect(ClickContextClassifier.classify(point: CGPoint(x: 20, y: 10), windows: screen).context == .menuBar)
        #expect(ClickContextClassifier.classify(point: CGPoint(x: 1210, y: 10), windows: screen).context == .menuBar)
    }

    @Test func dock() {
        #expect(ClickContextClassifier.classify(point: CGPoint(x: 500, y: 860), windows: screen).context == .dock)
    }

    @Test func titleBarAndContent() {
        let title = ClickContextClassifier.classify(point: CGPoint(x: 300, y: 110), windows: screen)
        #expect(title.context == .titleBar)
        let content = ClickContextClassifier.classify(point: CGPoint(x: 300, y: 300), windows: screen)
        #expect(content == .init(context: .content, raisedWindow: false, isExcluded: false))
    }

    @Test func aClickOnABackWindowRaisesIt() {
        let back = ClickContextClassifier.classify(point: CGPoint(x: 800, y: 600), windows: screen)
        #expect(back.context == .content)
        #expect(back.raisedWindow)
    }

    @Test func windowsKeptOutOfTheRecordingAreExcluded() {
        #expect(ClickContextClassifier.classify(point: CGPoint(x: 1100, y: 820), windows: screen).isExcluded)
    }

    @Test func menusFromTheMenuBarVersusContextMenus() {
        var windows = screen
        windows.insert(window(7, layer: 101, CGRect(x: 40, y: 24, width: 200, height: 300)), at: 0)
        windows.insert(window(8, layer: 101, CGRect(x: 320, y: 320, width: 200, height: 200)), at: 0)
        #expect(ClickContextClassifier.classify(point: CGPoint(x: 60, y: 100), windows: windows).context == .menuBar)
        #expect(ClickContextClassifier.classify(point: CGPoint(x: 340, y: 340), windows: windows).context == .content)
    }

    @Test func desktopClicksAreContent() {
        #expect(ClickContextClassifier.classify(point: CGPoint(x: 1300, y: 500), windows: screen).context == .content)
    }
}

@Suite("Activity sidecar")
@MainActor
struct ActivitySidecarTests {
    private func host(_ seconds: Double) -> CMTime { CMTime(seconds: 100 + seconds, preferredTimescale: 600) }

    @Test func eventsAreConvertedToOutputTimeWithoutPauses() {
        var timeline = PauseTimeline()
        timeline.pause(at: host(4))
        timeline.resume(at: host(6))
        var log = ActivityLogger.Log()
        log.clicks = [
            .init(hostTime: host(1), location: CGPoint(x: 0.5, y: 0.5), isRightClick: false, context: .content, raisedWindow: false),
            .init(hostTime: host(5), location: .zero, isRightClick: false, context: .content, raisedWindow: false), // paused
            .init(hostTime: host(8), location: CGPoint(x: 0.1, y: 0.1), isRightClick: true, context: .dock, raisedWindow: false),
        ]
        log.keys = [host(2), host(2.5), host(9)]
        log.appSwitches = [(host(8.2), "com.example.app")]
        log.pointer = [(host(0.5), CGPoint(x: 0.4, y: 0.4)), (host(7), CGPoint(x: 0.6, y: 0.6)), (host(30), .zero)]
        let sidecar = ScreenRecorder.makeSidecar(
            from: log, timeline: timeline, sessionStart: host(0),
            videoSize: CGSize(width: 100, height: 100), duration: 10, camera: nil
        )
        #expect(sidecar.version == RecordingSidecar.currentVersion)
        #expect(sidecar.clicks.map(\.time) == [1, 6])
        #expect(sidecar.clicks[1].context == .dock)
        #expect(sidecar.clicks[1].switchedApp == true)
        #expect(sidecar.clicks[0].switchedApp == false)
        #expect(sidecar.typing == [.init(start: 2, end: 2.5), .init(start: 7, end: 7)])
        #expect(sidecar.appSwitches.first.map { abs($0.time - 6.2) < 1e-6 } == true)

        let pointer = ScreenRecorder.makePointerPath(from: log, timeline: timeline, sessionStart: host(0), duration: 10)
        #expect(pointer.samples.map(\.time) == [0.5, 5]) // the last sample is past the end
    }
}
