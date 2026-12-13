import AppCore
import AppKit
import CoreMedia
import Foundation

/// Collects what the person does while recording (PRD REC-16, ADR-48):
/// clicks with their context, the pointer path, typing times, scrolls,
/// drags, and app switches. Everything is kept in host time; the recorder
/// converts it to output seconds through its pause timeline when it saves.
///
/// Typing needs Accessibility (like the keystroke display, REC-12); without
/// it the key monitor simply receives nothing. Nothing about *which* keys
/// were pressed is kept.
@MainActor
final class ActivityLogger {
    struct Click {
        var hostTime: CMTime
        var location: CGPoint
        var isRightClick: Bool
        var context: RecordingSidecar.ClickContext
        var raisedWindow: Bool
    }

    struct Drag {
        var start: CMTime
        var end: CMTime
        var from: CGPoint
        var to: CGPoint
        var bounds: CGRect
    }

    struct Log {
        var clicks: [Click] = []
        var pointer: [(time: CMTime, location: CGPoint)] = []
        var keys: [CMTime] = []
        var scrolls: [(time: CMTime, location: CGPoint, distance: Double)] = []
        var drags: [Drag] = []
        var appSwitches: [(time: CMTime, bundleID: String?)] = []
    }

    /// The recorded area in Quartz global coordinates (top-left origin).
    private let capturedFrame: () -> CGRect?
    /// Events while paused (or before the stream started) are dropped.
    private let isRecording: () -> Bool

    private(set) var log = Log()
    private var monitors: [Any] = []
    private var activationObserver: NSObjectProtocol?
    private var frameCache: (frame: CGRect?, at: CMTime)?
    private var lastPointerSample: CMTime = .negativeInfinity
    private var pendingDrag: (start: CMTime, from: CGPoint, bounds: CGRect, isChrome: Bool)?
    private var bundleIDs: [pid_t: String] = [:]

    init(capturedFrame: @escaping () -> CGRect?, isRecording: @escaping () -> Bool) {
        self.capturedFrame = capturedFrame
        self.isRecording = isRecording
    }

    func start() {
        stop()
        log = Log()
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        let moved: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let mask = mouseDown.union(moved).union([.leftMouseUp, .keyDown, .scrollWheel])
        let handler: (NSEvent) -> Void = { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            handler(event)
            return event
        }) {
            monitors.append(local)
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            MainActor.assumeIsolated { self?.logAppSwitch(bundleID: bundleID) }
        }
    }

    func stop() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        frameCache = nil
        pendingDrag = nil
    }

    // MARK: Events

    private func handle(_ event: NSEvent) {
        guard isRecording() else { return }
        let now = CMTime.hostNow
        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            logClick(at: now, isRight: event.type == .rightMouseDown)
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            logPointer(at: now)
            if event.type == .leftMouseDragged { extendDrag() }
        case .leftMouseUp:
            finishDrag(at: now)
        case .keyDown:
            // Shortcuts point at no place on screen; only typing counts.
            if event.modifierFlags.intersection([.command, .control]).isEmpty { log.keys.append(now) }
        case .scrollWheel:
            logScroll(event, at: now)
        default:
            break
        }
    }

    private func logClick(at now: CMTime, isRight: Bool) {
        let appKitPoint = NSEvent.mouseLocation
        let quartzPoint = RecordingGeometry.quartzPoint(fromAppKit: appKitPoint, primaryDisplayHeight: ScreenGeometry.primaryDisplayHeight)
        guard let location = normalized(quartzPoint, refreshFrame: true) else { return }
        let classification = ClickContextClassifier.classify(
            point: quartzPoint,
            windows: ClickContextClassifier.onScreenWindows(bundleID: bundleID(for:))
        )
        // A window kept out of the recording (Pankapture's own controls) isn't in the video.
        guard !classification.isExcluded else { return }
        log.clicks.append(Click(
            hostTime: now, location: location, isRightClick: isRight,
            context: classification.context, raisedWindow: classification.raisedWindow
        ))
        if !isRight {
            pendingDrag = (now, location, CGRect(origin: location, size: .zero), classification.context != .content)
        }
        logPointer(at: now, force: true)
    }

    private func logPointer(at now: CMTime, force: Bool = false) {
        guard force || (now - lastPointerSample).seconds >= 1 / PointerPath.maximumRate else { return }
        let quartzPoint = RecordingGeometry.quartzPoint(fromAppKit: NSEvent.mouseLocation, primaryDisplayHeight: ScreenGeometry.primaryDisplayHeight)
        guard let location = normalized(quartzPoint, clamped: false) else { return }
        lastPointerSample = now
        log.pointer.append((now, location))
    }

    private func extendDrag() {
        guard var drag = pendingDrag else { return }
        let quartzPoint = RecordingGeometry.quartzPoint(fromAppKit: NSEvent.mouseLocation, primaryDisplayHeight: ScreenGeometry.primaryDisplayHeight)
        guard let location = normalized(quartzPoint, clamped: false) else { return }
        drag.bounds = drag.bounds.union(CGRect(origin: location, size: .zero))
        pendingDrag = drag
    }

    private func finishDrag(at now: CMTime) {
        defer { pendingDrag = nil }
        guard let drag = pendingDrag, !drag.isChrome else { return }
        let quartzPoint = RecordingGeometry.quartzPoint(fromAppKit: NSEvent.mouseLocation, primaryDisplayHeight: ScreenGeometry.primaryDisplayHeight)
        let end = normalized(quartzPoint, clamped: false) ?? drag.from
        let bounds = drag.bounds.union(CGRect(origin: end, size: .zero))
        // A press that barely moved is a click, not a drag.
        guard hypot(bounds.width, bounds.height) >= 0.02 else { return }
        log.drags.append(Drag(start: drag.start, end: now, from: drag.from, to: end, bounds: bounds))
    }

    private func logScroll(_ event: NSEvent, at now: CMTime) {
        let quartzPoint = RecordingGeometry.quartzPoint(fromAppKit: NSEvent.mouseLocation, primaryDisplayHeight: ScreenGeometry.primaryDisplayHeight)
        guard let location = normalized(quartzPoint) else { return }
        let scale = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
        let distance = (abs(event.scrollingDeltaX) + abs(event.scrollingDeltaY)) * scale
        guard distance > 0 else { return }
        log.scrolls.append((now, location, distance))
    }

    private func logAppSwitch(bundleID: String?) {
        guard isRecording() else { return }
        log.appSwitches.append((.hostNow, bundleID))
    }

    // MARK: Helpers

    /// Normalized position in the recorded frame. The frame is looked up at
    /// most four times a second (a recorded window can move); clicks refresh it.
    private func normalized(_ quartzPoint: CGPoint, refreshFrame: Bool = false, clamped: Bool = true) -> CGPoint? {
        let now = CMTime.hostNow
        if refreshFrame || frameCache == nil || (now - (frameCache?.at ?? .zero)).seconds > 0.25 {
            frameCache = (capturedFrame(), now)
        }
        guard let frame = frameCache?.frame, frame.width > 0, frame.height > 0 else { return nil }
        let x = (quartzPoint.x - frame.minX) / frame.width
        let y = (quartzPoint.y - frame.minY) / frame.height
        if clamped {
            guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        } else {
            // Slightly outside is still useful to a follow camera; far outside isn't.
            guard (-0.1...1.1).contains(x), (-0.1...1.1).contains(y) else { return nil }
        }
        return CGPoint(x: x, y: y)
    }

    private func bundleID(for pid: pid_t) -> String? {
        if let cached = bundleIDs[pid] { return cached }
        let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        if let id { bundleIDs[pid] = id }
        return id
    }
}

/// Decides what a click landed on from the on-screen window list (ADR-48).
/// No window content is read, and no permission beyond screen recording's
/// window list is needed.
enum ClickContextClassifier {
    struct Window: Equatable {
        var number: Int = 0
        var ownerPID: pid_t
        var ownerBundleID: String?
        var layer: Int
        /// Quartz global, top-left origin.
        var bounds: CGRect
        /// `false` for windows kept out of screen capture.
        var isCapturable: Bool
        var alpha: Double
    }

    struct Classification: Equatable {
        var context: RecordingSidecar.ClickContext
        var raisedWindow: Bool
        /// The click landed on a window the recording doesn't show.
        var isExcluded: Bool
    }

    static let dockBundleID = "com.apple.dock"
    /// `kCGDockWindowLevel`, `kCGMainMenuWindowLevel`, `kCGStatusWindowLevel`,
    /// `kCGPopUpMenuWindowLevel`.
    static let dockLevel = 20
    static let menuBarLevels = 24...25
    static let popUpMenuLevel = 101
    /// Height of a standard window's title bar, points.
    static let titleBarHeight: CGFloat = 28
    /// Menus that open from the menu bar start this close to the screen's top.
    static let menuBarBand: CGFloat = 50

    /// `windows` front to back, as the window server lists them.
    static func classify(point: CGPoint, windows: [Window], screenTop: CGFloat? = nil) -> Classification {
        let hit = windows.first { $0.alpha > 0 && $0.layer >= 0 && $0.bounds.contains(point) }
        guard let hit else { return Classification(context: .content, raisedWindow: false, isExcluded: false) }
        if !hit.isCapturable { return Classification(context: .content, raisedWindow: false, isExcluded: true) }
        if hit.ownerBundleID == dockBundleID, hit.layer >= 0 {
            return Classification(context: .dock, raisedWindow: false, isExcluded: false)
        }
        if menuBarLevels.contains(hit.layer) {
            return Classification(context: .menuBar, raisedWindow: false, isExcluded: false)
        }
        if hit.layer == popUpMenuLevel {
            // A menu hanging from the menu bar is part of it; a context menu isn't.
            let top = screenTop ?? windows.filter { menuBarLevels.contains($0.layer) }.map(\.bounds.minY).min() ?? 0
            let context: RecordingSidecar.ClickContext = hit.bounds.minY - top <= menuBarBand ? .menuBar : .content
            return Classification(context: context, raisedWindow: false, isExcluded: false)
        }
        if hit.layer == 0 {
            let front = windows.first { $0.layer == 0 && $0.alpha > 0 && $0.isCapturable }
            let raised = front.map { $0.number != hit.number || $0.ownerPID != hit.ownerPID } ?? false
            let isTitleBar = point.y - hit.bounds.minY < titleBarHeight
            return Classification(context: isTitleBar ? .titleBar : .content, raisedWindow: raised, isExcluded: false)
        }
        return Classification(context: .content, raisedWindow: false, isExcluded: false)
    }

    /// The on-screen windows, front to back.
    static func onScreenWindows(bundleID: (pid_t) -> String?) -> [Window] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return list.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo) else { return nil }
            let sharing = info[kCGWindowSharingState as String] as? Int ?? Int(CGWindowSharingType.readOnly.rawValue)
            return Window(
                number: info[kCGWindowNumber as String] as? Int ?? 0,
                ownerPID: pid,
                ownerBundleID: bundleID(pid),
                layer: layer,
                bounds: bounds,
                isCapturable: sharing != Int(CGWindowSharingType.none.rawValue),
                alpha: info[kCGWindowAlpha as String] as? Double ?? 1
            )
        }
    }
}
