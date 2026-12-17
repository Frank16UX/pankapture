import CoreMedia

/// Keeps webcam timestamps on the host clock for a whole recording (CAM-8).
///
/// Some webcams stamp frames from their own clock, which can run a few
/// tenths of a percent off the host clock even after `CMSyncConvertTime`.
/// Over an 18-minute recording one USB camera fell 2.4 s behind, so the
/// edited video showed the speaker's lips ahead of their voice.
///
/// The delay from capture to delivery is close to constant, so its floor
/// (the smallest arrival − timestamp over the last few seconds; late
/// deliveries only raise it) moves with the drift. Frames keep their own
/// spacing, for smooth motion, and get an offset that follows that floor.
/// Pure (no clock reads), so it's testable with synthetic times.
struct CameraClockAligner {
    /// How far back the delay floor looks, and how long the first floor
    /// (the baseline every later one is compared with) is measured.
    static let window = 2.0
    /// Fastest the offset changes, seconds per second: far above real clock
    /// drift, slow enough that a burst of late deliveries barely moves frames.
    static let maxSlew = 0.01

    private var recent: [(arrival: Double, delay: Double)] = []
    private var firstArrival: Double?
    private var lastArrival: Double?
    private var baseline: Double?
    private(set) var offset = 0.0

    /// `time`: the frame's timestamp on the host clock. `arrival`: host time
    /// when it was delivered.
    mutating func aligned(_ time: CMTime, arrival: CMTime) -> CMTime {
        let stamp = time.seconds
        let now = arrival.seconds
        guard stamp.isFinite, now.isFinite else { return time }

        recent.append((now, now - stamp))
        while let first = recent.first, first.arrival < now - Self.window { recent.removeFirst() }
        let floor = recent.lazy.map(\.delay).min() ?? (now - stamp)
        let elapsed = lastArrival.map { max(0, now - $0) } ?? 0
        lastArrival = now
        let start = firstArrival ?? now
        firstArrival = start

        guard let baseline else {
            // The first window's floor is what "in step" looks like.
            if now - start >= Self.window { self.baseline = floor }
            return time
        }
        let step = Self.maxSlew * elapsed
        offset += min(max(floor - baseline - offset, -step), step)
        guard offset != 0 else { return time }
        return CMTimeAdd(time, CMTime(seconds: offset, preferredTimescale: 1_000_000_000))
    }
}
