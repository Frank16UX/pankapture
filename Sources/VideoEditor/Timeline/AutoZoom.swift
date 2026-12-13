import AppCore
import AutoEdit
import CoreGraphics
import Foundation

/// Auto zoom (VE-5, PRD §5.13): smart zoom's suggestions (`SmartZoomSuggester`,
/// which decides *when* to zoom) as the project's automatic zooms. The
/// follow camera (`FollowCamera`) decides where they look.
public enum AutoZoom {
    /// Automatic zooms for `suggestions`. `mode` is `.follow` when the
    /// recording has a pointer path, else the zooms keep their area.
    public static func segments(from suggestions: [ZoomSuggestion], mode: ZoomSegment.Mode) -> [ZoomSegment] {
        suggestions.map { suggestion in
            ZoomSegment(
                range: suggestion.range,
                rect: ZoomSegment.rect(center: suggestion.center, scale: suggestion.scale),
                isAutomatic: true,
                mode: mode
            )
        }
    }

    /// Smart zoom's zooms for a recording, with the project's sensitivity and level.
    public static func segments(
        for activity: ZoomActivity,
        settings: ZoomSettings,
        sourceDuration: Double,
        mode: ZoomSegment.Mode
    ) -> [ZoomSegment] {
        let suggester = SmartZoomSuggester(sensitivity: settings.sensitivity, scale: settings.defaultScale)
        return segments(from: suggester.suggest(activity, sourceDuration: sourceDuration), mode: mode)
    }
}
