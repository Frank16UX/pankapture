import CoreMedia
import Testing
@testable import Recording

/// Feeds 30 fps camera frames whose stamps run `drift` slow (0.0022 = the
/// 2.4 s over 18 minutes seen on a USB webcam), delivered after a 60 ms
/// pipeline delay plus up to `jitter` more. Returns (true capture time,
/// aligned stamp) per frame.
private func run(seconds: Double, drift: Double, jitter: Double) -> [(truth: Double, aligned: Double)] {
    var aligner = CameraClockAligner()
    var generator = SplitMix(seed: 7)
    var out: [(Double, Double)] = []
    let start = 5_000.0
    var frame = 0.0
    while frame / 30 < seconds {
        let truth = start + frame / 30
        let stamp = start + (frame / 30) * (1 - drift)
        let arrival = truth + 0.06 + jitter * generator.nextUnit()
        let aligned = aligner.aligned(CMTime(seconds: stamp, preferredTimescale: 1_000_000_000),
                                      arrival: CMTime(seconds: arrival, preferredTimescale: 1_000_000_000))
        out.append((truth, aligned.seconds))
        frame += 1
    }
    return out
}

/// Deterministic noise for the delivery jitter.
private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func nextUnit() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }
}

@Suite("CameraClockAligner")
struct CameraClockAlignerTests {
    /// A slow camera clock no longer falls behind the screen (CAM-8).
    @Test func driftingCameraStaysOnTheHostClock() throws {
        let frames = run(seconds: 1_100, drift: 0.0022, jitter: 0.03)
        let last = try #require(frames.last)
        // Uncorrected it would be 2.4 s behind by now.
        #expect(abs(last.aligned - last.truth) < 0.02)
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.aligned < $1.aligned })
    }

    /// A camera in step with the host clock keeps its own stamps: delivery
    /// jitter alone never moves frames.
    @Test func jitterAloneChangesNothing() {
        let frames = run(seconds: 120, drift: 0, jitter: 0.05)
        #expect(frames.allSatisfy { abs($0.aligned - $0.truth) < 0.005 })
    }

    /// One long stall (every delivery late for a while) moves frames only
    /// by the slew limit, and they come back once deliveries recover.
    @Test func aStallBarelyMovesFrames() {
        var aligner = CameraClockAligner()
        var worst = 0.0
        for frame in 0..<(30 * 60) {
            let truth = 100 + Double(frame) / 30
            let stalled = (30 * 20..<30 * 24).contains(frame)
            let arrival = truth + 0.05 + (stalled ? 1.5 : 0)
            let aligned = aligner.aligned(CMTime(seconds: truth, preferredTimescale: 600),
                                          arrival: CMTime(seconds: arrival, preferredTimescale: 600))
            worst = max(worst, abs(aligned.seconds - truth))
        }
        #expect(worst < 0.05)
        #expect(abs(aligner.offset) < 0.005)
    }
}
