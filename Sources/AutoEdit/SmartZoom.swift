import AppCore
import CoreGraphics
import Foundation

/// How readily smart zoom suggests zooms (PRD ZM-6).
public enum ZoomSensitivity: String, Codable, Sendable, CaseIterable {
    case fewer
    case balanced
    case more

    /// Events this far apart (seconds) or less can share one zoom.
    public var sessionGap: Double {
        switch self {
        case .fewer: 2
        case .balanced: 3
        case .more: 4.5
        }
    }

    /// The least evidence a stretch of work needs to get a zoom.
    var minimumScore: Double {
        switch self {
        case .fewer: 2
        case .balanced: 1
        case .more: 0.5
        }
    }
}

/// A suggested zoom (PRD ZM-1, ZM-2): when, and where the work starts.
/// A follow camera (ADR-49) decides where to look inside it.
public struct ZoomSuggestion: Equatable, Sendable {
    /// Source seconds.
    public var range: TimeRange
    /// Middle of the work, normalized, top-left origin.
    public var center: CGPoint
    public var scale: Double

    public init(range: TimeRange, center: CGPoint, scale: Double) {
        self.range = range
        self.center = center
        self.scale = scale
    }
}

/// What smart zoom reads about a recording.
public struct ZoomActivity: Sendable {
    public var sidecar: RecordingSidecar
    public var pointer: PointerPath
    /// How much of the picture changed near each click in the second or two
    /// after it (`ClickChangeProbe`), index-aligned with `sidecar.clicks`;
    /// `nil` where unknown. Empty when not measured.
    public var clickChange: [Double?]

    public init(sidecar: RecordingSidecar, pointer: PointerPath = .empty, clickChange: [Double?] = []) {
        self.sidecar = sidecar
        self.pointer = pointer
        self.clickChange = clickChange
    }
}

/// Finds stretches of focused work worth zooming into (PRD ZM-1, ZM-2, ZM-7;
/// ADR-49). Deciding *when* to zoom is kept apart from *where to look*, which
/// the follow camera works out per frame. Pure, so it's fully testable.
public struct SmartZoomSuggester: Sendable {
    public var sensitivity: ZoomSensitivity = .balanced
    public var scale: Double = 2
    /// A zoom starts this long before the first action (seconds).
    public var leadIn: Double = 0.5
    /// …and holds this long after the last one.
    public var hold: Double = 1.2
    /// After typing, the result is usually right where the caret was.
    public var holdAfterTyping: Double = 0.8
    public var minimumDuration: Double = 1.5
    /// Neighbouring zooms closer than this merge.
    public var mergeGap: Double = 1
    /// A click followed by the pointer travelling this far (normalized)
    /// within `transitWindow` was on the way somewhere else.
    public var transitDistance: Double = 0.3
    public var transitWindow: Double = 0.6
    /// Typing shorter than this is a key or two, not work to watch.
    public var minimumTyping: Double = 0.8
    /// Scrolling this far (points) or this long breaks a stretch of work:
    /// the view moved on to something else (ZM-1, "scrolling through a long page").
    public var longScrollDistance: Double = 600
    public var longScrollDuration: Double = 1.5
    /// Share of the area near a click that must change for the click to have
    /// visibly done something (`ClickChangeProbe`).
    public var changeThreshold: Double = ClickChangeProbe.changeThreshold

    public init() {}

    public init(sensitivity: ZoomSensitivity, scale: Double = 2) {
        self.sensitivity = sensitivity
        self.scale = scale
    }

    /// One thing the person did that a viewer would want to see up close.
    struct Event: Equatable {
        enum Kind: Equatable { case click, typing, drag }
        var kind: Kind
        var start: Double
        var end: Double
        /// Normalized area the event covers (a point for clicks).
        var area: CGRect
        /// How sure we are it matters: 1 for a plain click.
        var weight: Double
    }

    public func suggest(_ activity: ZoomActivity, sourceDuration: Double) -> [ZoomSuggestion] {
        guard sourceDuration > 0 else { return [] }
        let signpostID = Log.signposter.makeSignpostID()
        let interval = Log.signposter.beginInterval("smartZoom", id: signpostID)
        defer { Log.signposter.endInterval("smartZoom", interval) }
        let events = self.events(activity, sourceDuration: sourceDuration)
        let breaks = self.breaks(activity.sidecar)
        let sessions = self.sessions(events, breaks: breaks)
            .filter { $0.reduce(0) { $0 + $1.weight } >= sensitivity.minimumScore }
        return ranges(sessions, sourceDuration: sourceDuration)
    }

    // MARK: Events (ZM-1)

    func events(_ activity: ZoomActivity, sourceDuration: Double) -> [Event] {
        let sidecar = activity.sidecar
        var events: [Event] = []
        for (index, click) in sidecar.clicks.enumerated() where click.time >= 0 && click.time <= sourceDuration {
            let change = index < activity.clickChange.count ? activity.clickChange[index] : nil
            guard let weight = clickWeight(click, change: change, pointer: activity.pointer, hasLog: sidecar.hasActivityLog) else { continue }
            events.append(Event(kind: .click, start: click.time, end: click.time, area: CGRect(origin: click.location, size: .zero), weight: weight))
        }
        for run in sidecar.typing where run.duration >= minimumTyping && run.start <= sourceDuration {
            let anchor = typingAnchor(before: run.start, sidecar: sidecar, pointer: activity.pointer)
            guard let anchor else { continue }
            events.append(Event(kind: .typing, start: run.start, end: min(run.end, sourceDuration), area: CGRect(origin: anchor, size: .zero), weight: 2))
        }
        for drag in sidecar.drags where drag.start <= sourceDuration {
            events.append(Event(kind: .drag, start: drag.start, end: min(drag.end, sourceDuration), area: drag.bounds, weight: 1.5))
        }
        return events.sorted { $0.start < $1.start }
    }

    /// `nil` drops the click.
    func clickWeight(_ click: RecordingSidecar.Click, change: Double?, pointer: PointerPath, hasLog: Bool) -> Double? {
        if click.isOnChrome || click.onlyActivates { return nil }
        if isTransit(click, pointer: pointer) { return nil }
        guard let change else {
            // Unknown: a click with context passes on its own (ZM-1); an old
            // recording's click with nothing measured keeps today's behavior.
            return 1
        }
        if change >= changeThreshold { return 1.5 }
        // Older recordings have nothing else to go on (ZM-7).
        return hasLog ? 0.5 : nil
    }

    /// The pointer left the click's area right away: it was on the way.
    func isTransit(_ click: RecordingSidecar.Click, pointer: PointerPath) -> Bool {
        guard !pointer.isEmpty else { return false }
        let window = click.time...(click.time + transitWindow)
        var farthest = 0.0
        for sample in pointer.samples(in: window) {
            farthest = max(farthest, hypot(sample.location.x - click.location.x, sample.location.y - click.location.y))
        }
        if let end = pointer.location(at: window.upperBound) {
            farthest = max(farthest, hypot(end.x - click.location.x, end.y - click.location.y))
        }
        return farthest > transitDistance
    }

    /// Where typing happens: the last content click in the 10 s before it
    /// (people click into a field, then type), else the pointer.
    func typingAnchor(before time: Double, sidecar: RecordingSidecar, pointer: PointerPath) -> CGPoint? {
        let click = sidecar.clicks.last { $0.time <= time && $0.time >= time - 10 && !$0.isOnChrome }
        return click?.location ?? pointer.location(at: time)
    }

    /// Times where the work moved elsewhere: app switches and long scrolls.
    func breaks(_ sidecar: RecordingSidecar) -> [Double] {
        let scrolls = sidecar.scrolls
            .filter { $0.distance >= longScrollDistance || $0.end - $0.start >= longScrollDuration }
            .map(\.start)
        return (sidecar.appSwitches.map(\.time) + scrolls).sorted()
    }

    // MARK: Sessions (ZM-2)

    /// Events join while they're close in time, fit within twice the zoomed
    /// view, and nothing in between moved the work elsewhere.
    func sessions(_ events: [Event], breaks: [Double]) -> [[Event]] {
        let maximumSide = min(1, 2 / scale)
        var sessions: [[Event]] = []
        var bounds = CGRect.null
        var lastEnd = -Double.infinity
        for event in events {
            let joined = bounds.union(event.area)
            let fits = joined.width <= maximumSide && joined.height <= maximumSide
            let broken = breaks.contains { $0 > lastEnd && $0 < event.start }
            if !sessions.isEmpty, event.start - lastEnd <= sensitivity.sessionGap, fits, !broken {
                sessions[sessions.count - 1].append(event)
                bounds = joined
            } else if event.area.width <= maximumSide, event.area.height <= maximumSide {
                sessions.append([event])
                bounds = event.area
            } else {
                // Bigger than any zoom can show (a window dragged across the screen).
                bounds = .null
                lastEnd = -.infinity
                continue
            }
            lastEnd = max(lastEnd, event.end)
        }
        return sessions
    }

    // MARK: Ranges

    func ranges(_ sessions: [[Event]], sourceDuration: Double) -> [ZoomSuggestion] {
        var zooms: [ZoomSuggestion] = []
        var areas: [CGRect] = []
        for session in sessions {
            guard let first = session.first, let last = session.max(by: { $0.end < $1.end }) else { continue }
            let area = session.reduce(CGRect.null) { $0.union($1.area) }
            var start = first.start - leadIn
            var end = last.end + (last.kind == .typing ? holdAfterTyping : hold)
            if end - start < minimumDuration { end = start + minimumDuration }
            if start < 0 { end = min(sourceDuration, end - start); start = 0 }
            if end > sourceDuration { start = max(0, start - (end - sourceDuration)); end = sourceDuration }
            guard end - start > 0.3 else { continue }
            if let previous = zooms.last, start - previous.range.end < mergeGap {
                // Close neighbours become one zoom that pans instead of
                // zooming out and back in (ZM-2).
                zooms[zooms.count - 1].range = TimeRange(start: previous.range.start, end: max(previous.range.end, end))
                areas[areas.count - 1] = areas[areas.count - 1].union(area)
                zooms[zooms.count - 1].center = CGPoint(x: areas[areas.count - 1].midX, y: areas[areas.count - 1].midY)
                continue
            }
            zooms.append(ZoomSuggestion(range: TimeRange(start: start, end: end), center: CGPoint(x: area.midX, y: area.midY), scale: scale))
            areas.append(area)
        }
        return zooms
    }
}
