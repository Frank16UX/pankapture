import CoreGraphics
import Foundation

/// Where the pointer was over a recording (PRD REC-16, ADR-48), for zooms that
/// follow it (ZM-3). Sampled only while the pointer moves, at most 60 times a
/// second.
///
/// Stored beside the sidecar as `Sidecars/<video>.pointer`: little-endian
/// `Float32` triples (output seconds, x, y), positions normalized to the
/// recorded frame with a top-left origin. 15 minutes of constant movement is
/// under 700 KB.
public struct PointerPath: Equatable, Sendable {
    public struct Sample: Equatable, Sendable {
        /// Output seconds (pauses removed).
        public var time: Double
        /// Normalized, top-left origin. May lie slightly outside 0…1 when the
        /// pointer leaves the recorded area.
        public var location: CGPoint

        public init(time: Double, location: CGPoint) {
            self.time = time
            self.location = location
        }
    }

    /// Sorted by time.
    public private(set) var samples: [Sample]

    public init(samples: [Sample]) {
        self.samples = samples.sorted { $0.time < $1.time }
    }

    public static let empty = PointerPath(samples: [])
    public static let maximumRate: Double = 60

    public var isEmpty: Bool { samples.isEmpty }

    /// The pointer at `time`: interpolated between samples, held before the
    /// first and after the last (it didn't move then). `nil` when empty.
    public func location(at time: Double) -> CGPoint? {
        guard let first = samples.first, let last = samples.last else { return nil }
        if time <= first.time { return first.location }
        if time >= last.time { return last.location }
        let upper = firstIndex(after: time)
        let a = samples[upper - 1]
        let b = samples[upper]
        let span = b.time - a.time
        // A long gap means the pointer rested, then moved: hold, don't glide.
        guard span > 0, span < 0.25 else { return a.location }
        let t = CGFloat((time - a.time) / span)
        return CGPoint(x: a.location.x + (b.location.x - a.location.x) * t, y: a.location.y + (b.location.y - a.location.y) * t)
    }

    /// Samples with `range.lowerBound <= time <= range.upperBound`.
    public func samples(in range: ClosedRange<Double>) -> ArraySlice<Sample> {
        guard !samples.isEmpty else { return [] }
        let lower = firstIndex(notBefore: range.lowerBound)
        var upper = lower
        while upper < samples.count, samples[upper].time <= range.upperBound { upper += 1 }
        return samples[lower..<upper]
    }

    /// How far (normalized) the pointer travels during `range`.
    public func distance(in range: ClosedRange<Double>) -> Double {
        var total = 0.0
        var previous = location(at: range.lowerBound)
        for sample in samples(in: range) {
            if let p = previous { total += hypot(sample.location.x - p.x, sample.location.y - p.y) }
            previous = sample.location
        }
        if let p = previous, let end = location(at: range.upperBound) { total += hypot(end.x - p.x, end.y - p.y) }
        return total
    }

    /// Index of the first sample with `time > value` (binary search).
    private func firstIndex(after value: Double) -> Int {
        var low = 0
        var high = samples.count
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].time <= value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Index of the first sample with `time >= value`.
    private func firstIndex(notBefore value: Double) -> Int {
        var low = 0
        var high = samples.count
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].time < value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    // MARK: File

    public var encoded: Data {
        var data = Data(capacity: samples.count * 12)
        for sample in samples {
            for value in [Float32(sample.time), Float32(sample.location.x), Float32(sample.location.y)] {
                withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    /// Decodes `encoded`; a trailing partial triple is ignored.
    public init(encoded data: Data) {
        let count = data.count / 12
        var samples: [Sample] = []
        samples.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            func value(_ offset: Int) -> Double {
                Double(Float32(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))))
            }
            for index in 0..<count {
                let base = index * 12
                samples.append(Sample(time: value(base), location: CGPoint(x: value(base + 4), y: value(base + 8))))
            }
        }
        self.init(samples: samples)
    }

    public static func location(for videoURL: URL) -> URL {
        AppPaths.sidecars.appendingPathComponent(videoURL.lastPathComponent).appendingPathExtension("pointer")
    }

    public static func load(for videoURL: URL) -> PointerPath? {
        guard let data = try? Data(contentsOf: location(for: videoURL)), !data.isEmpty else { return nil }
        return PointerPath(encoded: data)
    }

    public func save(for videoURL: URL) throws {
        try AppPaths.ensure(AppPaths.sidecars)
        try encoded.write(to: Self.location(for: videoURL), options: .atomic)
    }
}

/// Turns raw input events, already in output seconds, into the sidecar's
/// activity log (ADR-48). Pure, so the recorder's rules are testable.
public enum ActivityAssembler {
    /// Runs of key-downs less than `gap` apart. Times only.
    public static func typingRuns(keyTimes: [Double], gap: Double = RecordingSidecar.TimeSpan.typingGap) -> [RecordingSidecar.TimeSpan] {
        var runs: [RecordingSidecar.TimeSpan] = []
        for time in keyTimes.sorted() {
            if let last = runs.last, time - last.end < gap {
                runs[runs.count - 1].end = time
            } else {
                runs.append(.init(start: time, end: time))
            }
        }
        return runs
    }

    public struct ScrollEvent: Equatable, Sendable {
        public var time: Double
        public var location: CGPoint
        /// Points scrolled by this event (both axes, absolute).
        public var distance: Double

        public init(time: Double, location: CGPoint, distance: Double) {
            self.time = time
            self.location = location
            self.distance = distance
        }
    }

    /// Scroll events less than `Scroll.gap` apart join one run, placed where
    /// it started.
    public static func scrollRuns(_ events: [ScrollEvent]) -> [RecordingSidecar.Scroll] {
        var runs: [RecordingSidecar.Scroll] = []
        for event in events.sorted(by: { $0.time < $1.time }) {
            if let last = runs.last, event.time - last.end < RecordingSidecar.Scroll.gap {
                runs[runs.count - 1].end = event.time
                runs[runs.count - 1].distance += event.distance
            } else {
                runs.append(.init(start: event.time, end: event.time, location: event.location, distance: event.distance))
            }
        }
        return runs
    }

    /// Marks clicks followed closely by another app coming to the front.
    /// Activation is reported a little after the click that caused it.
    public static func markingAppSwitches(
        _ clicks: [RecordingSidecar.Click],
        switches: [RecordingSidecar.AppSwitch],
        window: ClosedRange<Double> = -0.05...0.5
    ) -> [RecordingSidecar.Click] {
        let times = switches.map(\.time).sorted()
        return clicks.map { click in
            var click = click
            click.switchedApp = times.contains { ($0 - click.time) >= window.lowerBound && ($0 - click.time) <= window.upperBound }
            return click
        }
    }
}
