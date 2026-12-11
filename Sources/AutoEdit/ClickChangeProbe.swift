import AppCore
import AVFoundation
import CoreGraphics
import Foundation

/// Measures whether the picture changed near each click (PRD ZM-7, ADR-49):
/// a click that opens a menu, selects a row or changes a page did something
/// worth seeing; one that changed nothing nearby probably didn't.
///
/// Compares a small frame from just before each click with one from the
/// second or two after it, inside the area around the click. To stay cheap
/// on long recordings, the frames come from the nearest keyframes (the
/// recorder writes one at least every 2 s), so no long runs are decoded.
public enum ClickChangeProbe {
    /// Share of the area around a click whose gray level must move for the
    /// click to count as having changed something: a menu or a selected row.
    public static let changeThreshold = 0.01
    /// Half the side of the compared area, normalized (the zoomed view at 2×).
    static let radius: CGFloat = 0.25
    static let sampleWidth = 160

    /// Index-aligned with `clicks`; `nil` where no frames could be read.
    public static func measure(asset: AVURLAsset, clicks: [RecordingSidecar.Click]) async -> [Double?] {
        guard !clicks.isEmpty, (try? await asset.loadTracks(withMediaType: .video).isEmpty) == false else {
            return Array(repeating: nil, count: clicks.count)
        }
        let signpostID = Log.signposter.makeSignpostID()
        let interval = Log.signposter.beginInterval("clickChange", id: signpostID)
        defer { Log.signposter.endInterval("clickChange", interval) }

        // Before: somewhere in the 2 s up to just before the click. After:
        // somewhere in the 2 s from just after it. Rounded so nearby clicks
        // share frames.
        func key(_ seconds: Double) -> Int64 { Int64((max(0, seconds) * 10).rounded()) }
        var times = Set<Int64>()
        for click in clicks {
            times.insert(key(click.time - 1.1))
            times.insert(key(click.time + 1.1))
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: sampleWidth, height: sampleWidth)
        let tolerance = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance

        var frames: [Int64: (pixels: [UInt8], width: Int, height: Int)] = [:]
        let requests = times.sorted().map { CMTime(value: $0, timescale: 10) }
        for await result in generator.images(for: requests) {
            if Task.isCancelled { break }
            guard let image = try? result.image else { continue }
            let width = image.width
            let height = image.height
            if let pixels = ScreenActivityProbe.grayscale(image, width: width, height: height) {
                frames[result.requestedTime.convertScale(10, method: .roundHalfAwayFromZero).value] = (pixels, width, height)
            }
        }

        return clicks.map { click in
            guard let before = frames[key(click.time - 1.1)], let after = frames[key(click.time + 1.1)],
                  before.width == after.width, before.height == after.height else { return nil }
            return changedFraction(before.pixels, after.pixels, width: before.width, height: before.height, around: click.location)
        }
    }

    /// Share of pixels within `radius` of `location` (normalized, top-left
    /// origin) whose gray level moved by more than the auto-edit threshold.
    static func changedFraction(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int, around location: CGPoint) -> Double {
        guard a.count == b.count, a.count == width * height, width > 0, height > 0 else { return 0 }
        let minX = max(0, Int(((location.x - radius) * CGFloat(width)).rounded(.down)))
        let maxX = min(width, Int(((location.x + radius) * CGFloat(width)).rounded(.up)))
        let minY = max(0, Int(((location.y - radius) * CGFloat(height)).rounded(.down)))
        let maxY = min(height, Int(((location.y + radius) * CGFloat(height)).rounded(.up)))
        guard maxX > minX, maxY > minY else { return 0 }
        var changed = 0
        for y in minY..<maxY {
            let row = y * width
            for x in minX..<maxX where abs(Int(a[row + x]) - Int(b[row + x])) > ScreenActivityProbe.pixelThreshold {
                changed += 1
            }
        }
        return Double(changed) / Double((maxX - minX) * (maxY - minY))
    }
}
