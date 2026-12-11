import CoreGraphics
import Foundation

/// Metadata captured alongside a screen recording and consumed by the video
/// editor (auto-zoom, VE-5 and PRD §5.13). Shared by the `Recording` (writer)
/// and `VideoEditor` (reader) modules, which never import each other.
///
/// Stored as JSON at `RecordingSidecar.location(for:)`, keyed by the video's
/// file name, so the user's save folder stays free of extra files. The
/// pointer path, which is much larger, sits beside it (`PointerPath`).
///
/// Version 2 adds the activity log (PRD REC-16, ADR-48): each click's context,
/// typing, scrolls, drags, and app switches. Every version 2 field is
/// optional in the file, so version 1 sidecars still decode.
public struct RecordingSidecar: Codable, Equatable, Sendable {
    public static let currentVersion = 2

    public var version: Int
    /// Pixel size of the recorded video frames.
    public var videoSize: CGSize
    /// Seconds of output timeline (pauses already removed).
    public var duration: Double
    public var clicks: [Click]
    /// Where the webcam bubble was, when the camera was recorded as its own
    /// track ("Camera"). `nil` for recordings without one.
    public var camera: Camera?
    /// Runs of typing (key-downs less than `TimeSpan.typingGap` apart).
    /// Times only: which keys were pressed is never recorded. Empty without
    /// Accessibility permission, or in version 1 sidecars.
    public var typing: [TimeSpan]
    public var scrolls: [Scroll]
    public var drags: [Drag]
    /// The front app changing, for instance after a click on another app's window.
    public var appSwitches: [AppSwitch]

    /// Whether this recording logged its activity (version 2 or later):
    /// clicks carry their context, and empty lists mean "none happened",
    /// not "unknown".
    public var hasActivityLog: Bool { version >= 2 }

    public init(
        version: Int = Self.currentVersion,
        videoSize: CGSize,
        duration: Double,
        clicks: [Click] = [],
        camera: Camera? = nil,
        typing: [TimeSpan] = [],
        scrolls: [Scroll] = [],
        drags: [Drag] = [],
        appSwitches: [AppSwitch] = []
    ) {
        self.version = version
        self.videoSize = videoSize
        self.duration = duration
        self.clicks = clicks
        self.camera = camera
        self.typing = typing
        self.scrolls = scrolls
        self.drags = drags
        self.appSwitches = appSwitches
    }

    private enum CodingKeys: String, CodingKey {
        case version, videoSize, duration, clicks, camera, typing, scrolls, drags, appSwitches
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        videoSize = try container.decode(CGSize.self, forKey: .videoSize)
        duration = try container.decode(Double.self, forKey: .duration)
        clicks = try container.decodeIfPresent([Click].self, forKey: .clicks) ?? []
        camera = try container.decodeIfPresent(Camera.self, forKey: .camera)
        typing = try container.decodeIfPresent([TimeSpan].self, forKey: .typing) ?? []
        scrolls = try container.decodeIfPresent([Scroll].self, forKey: .scrolls) ?? []
        drags = try container.decodeIfPresent([Drag].self, forKey: .drags) ?? []
        appSwitches = try container.decodeIfPresent([AppSwitch].self, forKey: .appSwitches) ?? []
    }

    /// The bubble as it looked on screen, relative to the recorded frame.
    public struct Camera: Codable, Equatable, Sendable {
        /// Bubble center, normalized to the recorded frame: (0,0) top-left.
        public var center: CGPoint
        /// Bubble width as a fraction of the recorded frame's shorter side.
        public var size: Double
        /// `true` for a circle, `false` for a rounded square or rectangle.
        public var isCircle: Bool
        /// "circle", "square", or "roundedRectangle" (4:3); `nil` in sidecars
        /// written before squares existed (then `isCircle` decides).
        public var shape: String?
        /// Whether the preview was mirrored (the track itself never is).
        public var isMirrored: Bool

        public init(center: CGPoint, size: Double, isCircle: Bool, shape: String? = nil, isMirrored: Bool) {
            self.center = center
            self.size = size
            self.isCircle = isCircle
            self.shape = shape
            self.isMirrored = isMirrored
        }
    }

    public struct Click: Codable, Equatable, Sendable {
        /// Seconds from the start of the output timeline (pauses removed).
        public var time: Double
        /// Normalized position in the video frame: (0,0) top-left, (1,1) bottom-right.
        public var location: CGPoint
        public var isRightClick: Bool
        /// What was under the pointer. `nil` in version 1 sidecars.
        public var context: ClickContext?
        /// The click made another app the front app (ADR-48).
        public var switchedApp: Bool?
        /// The click landed on a window that wasn't the front one, so its
        /// first effect was bringing that window forward.
        public var raisedWindow: Bool?

        public init(
            time: Double,
            location: CGPoint,
            isRightClick: Bool = false,
            context: ClickContext? = nil,
            switchedApp: Bool? = nil,
            raisedWindow: Bool? = nil
        ) {
            self.time = time
            self.location = location
            self.isRightClick = isRightClick
            self.context = context
            self.switchedApp = switchedApp
            self.raisedWindow = raisedWindow
        }

        /// A click on the menu bar, the Dock, or a title bar: it changes what
        /// is on screen, but there's nothing there worth zooming into.
        public var isOnChrome: Bool {
            switch context {
            case .menuBar, .dock, .titleBar: true
            case .content, nil: false
            }
        }

        /// The click only brought something forward (ZM-1).
        public var onlyActivates: Bool { switchedApp == true || raisedWindow == true }
    }

    /// Where a click landed, from the window list at click time (ADR-48).
    public enum ClickContext: String, Codable, Sendable, CaseIterable {
        /// Inside a window's content: buttons, fields, lists, pages.
        case content
        case menuBar
        case dock
        /// The top strip of a standard window (title, traffic lights).
        case titleBar
    }

    /// A start and end, in output seconds.
    public struct TimeSpan: Codable, Equatable, Sendable {
        public var start: Double
        public var end: Double

        public init(start: Double, end: Double) {
            self.start = start
            self.end = max(start, end)
        }

        public var duration: Double { end - start }

        /// Key-downs closer than this (seconds) belong to the same run of typing.
        public static let typingGap = 1.2
    }

    /// A run of scrolling: wheel or trackpad events less than `gap` apart.
    public struct Scroll: Codable, Equatable, Sendable {
        public var start: Double
        public var end: Double
        /// Where the pointer was, normalized, top-left origin.
        public var location: CGPoint
        /// Total distance scrolled, in points (both axes, absolute).
        public var distance: Double

        public init(start: Double, end: Double, location: CGPoint, distance: Double) {
            self.start = start
            self.end = max(start, end)
            self.location = location
            self.distance = distance
        }

        public static let gap = 0.4
    }

    /// A press, move, and release of the left button over some distance.
    public struct Drag: Codable, Equatable, Sendable {
        public var start: Double
        public var end: Double
        /// Normalized, top-left origin.
        public var from: CGPoint
        public var to: CGPoint
        /// Everything the pointer covered while dragging, normalized.
        public var bounds: CGRect

        public init(start: Double, end: Double, from: CGPoint, to: CGPoint, bounds: CGRect) {
            self.start = start
            self.end = max(start, end)
            self.from = from
            self.to = to
            self.bounds = bounds
        }
    }

    public struct AppSwitch: Codable, Equatable, Sendable {
        public var time: Double
        /// The app that came to the front.
        public var bundleID: String?

        public init(time: Double, bundleID: String?) {
            self.time = time
            self.bundleID = bundleID
        }
    }

    public static func location(for videoURL: URL) -> URL {
        AppPaths.sidecars.appendingPathComponent(videoURL.lastPathComponent).appendingPathExtension("json")
    }

    public static func load(for videoURL: URL) -> RecordingSidecar? {
        guard let data = try? Data(contentsOf: location(for: videoURL)) else { return nil }
        return try? JSONDecoder().decode(RecordingSidecar.self, from: data)
    }

    public func save(for videoURL: URL) throws {
        try AppPaths.ensure(AppPaths.sidecars)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.location(for: videoURL), options: .atomic)
    }
}
