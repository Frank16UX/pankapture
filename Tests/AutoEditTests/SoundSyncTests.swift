import Foundation
import Testing
@testable import AutoEdit

/// Sync by Sound (PRD MD-5, ADR-51): synthetic speech-like sound, so the
/// expected offsets are exact.
@Suite("Sync by sound")
struct SoundSyncTests {
    private static let rate = SoundSync.sampleRate

    /// Reproducible pseudo-random numbers (SplitMix64).
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Syllable-like bursts of shaped noise and tone with pauses between
    /// them, like someone talking.
    private func speech(seconds: Double, seed: UInt64) -> [Float] {
        var random = Generator(state: seed)
        let count = Int(seconds * Self.rate)
        var samples = [Float](repeating: 0, count: count)
        var position = 0
        while position < count {
            position += Int(Double.random(in: 0.05...0.45, using: &random) * Self.rate)
            let length = Int(Double.random(in: 0.08...0.3, using: &random) * Self.rate)
            let amplitude = Float.random(in: 0.2...0.9, using: &random)
            let pitch = Double.random(in: 90...260, using: &random)
            var low: Float = 0
            for n in 0..<length where position + n < count {
                let shape = Float(sin(Double.pi * Double(n) / Double(length)))
                let noise = Float.random(in: -1...1, using: &random)
                low += 0.3 * (noise - low)
                let voice = Float(sin(2 * Double.pi * pitch * Double(n) / Self.rate))
                samples[position + n] = amplitude * shape * (0.6 * voice + 0.4 * low + 0.2 * noise)
            }
            position += length
        }
        return samples
    }

    /// `source` heard by another microphone: quieter, with its own hiss.
    private func otherMicrophone(_ source: ArraySlice<Float>, seed: UInt64) -> [Float] {
        var random = Generator(state: seed)
        return source.map { 0.5 * $0 + Float.random(in: -0.01...0.01, using: &random) }
    }

    @Test func findsTheOffsetToAMillisecond() throws {
        let recording = speech(seconds: 60, seed: 1)
        let start = Int(12.34 * Self.rate)
        let clip = otherMicrophone(recording[start..<(start + Int(25 * Self.rate))], seed: 2)
        let match = try #require(SoundSync.match(reference: recording, clip: clip))
        #expect(match.isMatched)
        #expect(abs(match.offset - 12.34) < 0.001)
        #expect(match.rate == 1)
    }

    /// A phone started before the screen recording: the clip's start
    /// lies before the recording's.
    @Test func findsAClipThatStartedFirst() throws {
        let sound = speech(seconds: 45, seed: 3)
        let recording = Array(sound[Int(3 * Self.rate)...])
        let clip = otherMicrophone(sound[0..<Int(20 * Self.rate)], seed: 4)
        let match = try #require(SoundSync.match(reference: recording, clip: clip))
        #expect(match.isMatched)
        #expect(abs(match.offset + 3) < 0.001)
    }

    @Test func unrelatedSoundIsNotMatched() {
        let recording = speech(seconds: 40, seed: 5)
        let clip = speech(seconds: 15, seed: 6)
        let match = SoundSync.match(reference: recording, clip: clip)
        #expect(match.map { !$0.isMatched } ?? true)
    }

    @Test func silenceIsNotMatched() {
        let recording = speech(seconds: 20, seed: 7)
        let clip = [Float](repeating: 0, count: Int(5 * Self.rate))
        let match = SoundSync.match(reference: recording, clip: clip)
        #expect(match.map { !$0.isMatched } ?? true)
    }

    /// `seconds` of `sound` from `start`, heard by a camera whose clock runs
    /// `rate` clip seconds per sound second.
    private func driftingClip(of sound: [Float], start: Double, seconds: Double, rate: Double, seed: UInt64) -> [Float] {
        let count = Int(seconds * Self.rate)
        var random = Generator(state: seed)
        var clip = [Float](repeating: 0, count: count)
        for n in 0..<count {
            let position = start * Self.rate + Double(n) / rate
            let index = Int(position)
            let fraction = Float(position - Double(index))
            let value = sound[index] * (1 - fraction) + sound[index + 1] * fraction
            clip[n] = 0.5 * value + Float.random(in: -0.01...0.01, using: &random)
        }
        return clip
    }

    /// Two clocks that run at slightly different speeds drift apart over a
    /// long take; the match measures that and returns it as a rate.
    @Test func correctsClockDrift() throws {
        let recording = speech(seconds: 120, seed: 8)
        let offset = 10.0
        let clipRate = 1.0003 // clip seconds per recording second
        let clip = driftingClip(of: recording, start: offset, seconds: 90, rate: clipRate, seed: 9)
        let match = try #require(SoundSync.match(reference: recording, clip: clip, driftCheckDuration: 60))
        #expect(match.isMatched)
        #expect(abs(match.rate - clipRate) < 0.00001)
        // Well within a frame (MD-5).
        #expect(abs(match.offset - offset) < 0.002)
        // The clip's last second lands where it was heard.
        let end = match.offset + 89 / match.rate
        #expect(abs(end - (offset + 89 / clipRate)) < 0.002)
    }

    /// A long take that runs past either end of the recording: the drift
    /// is measured only where both heard the same sound.
    struct Overhang: Sendable, CustomTestStringConvertible {
        /// Sound seconds where the recording starts and ends.
        var recording: ClosedRange<Double>
        /// Sound seconds where the clip starts.
        var clipStart: Double
        var testDescription: String

        static let all = [
            Overhang(recording: 0.5...120, clipStart: 0, testDescription: "clip starts 0.5 s before the recording"),
            Overhang(recording: 5...120, clipStart: 0, testDescription: "clip starts 5 s before the recording"),
            Overhang(recording: 0...95, clipStart: 10, testDescription: "clip ends 5 s after the recording"),
        ]
    }

    @Test(arguments: Overhang.all)
    func correctsDriftWhenTheClipRunsPastTheRecording(_ overhang: Overhang) throws {
        let sound = speech(seconds: 121, seed: 12)
        let recording = Array(sound[Int(overhang.recording.lowerBound * Self.rate)..<Int(overhang.recording.upperBound * Self.rate)])
        let clipRate = 1.0003
        let clip = driftingClip(of: sound, start: overhang.clipStart, seconds: 90, rate: clipRate, seed: 13)
        let offset = overhang.clipStart - overhang.recording.lowerBound
        let match = try #require(SoundSync.match(reference: recording, clip: clip, driftCheckDuration: 60))
        #expect(match.isMatched)
        #expect(abs(match.rate - clipRate) < 0.00001)
        #expect(abs(match.offset - offset) < 0.002)
        let end = match.offset + 89 / match.rate
        #expect(abs(end - (offset + 89 / clipRate)) < 0.002)
    }


    @Test func shortClipsAreNotCheckedForDrift() throws {
        let recording = speech(seconds: 40, seed: 10)
        let clip = otherMicrophone(recording[Int(5 * Self.rate)..<Int(30 * Self.rate)], seed: 11)
        let match = try #require(SoundSync.match(reference: recording, clip: clip, driftCheckDuration: 60))
        #expect(match.rate == 1)
    }

    @Test func crossCorrelationLagsLineUp() {
        let a: [Float] = [0, 0, 0, 1, 2, 1, 0, 0]
        let b: [Float] = [1, 2, 1]
        let correlation = SoundSync.crossCorrelation(a, b)
        #expect(correlation.count == a.count + b.count - 1)
        let best = correlation.max { $0.value < $1.value }
        #expect(best?.lag == 3)
        // Unnormalized: compare with the neighbor (1·1 + 2·2 + 1·1 = 6 against 4).
        let neighbor = correlation.first { $0.lag == 4 }
        #expect(abs((best?.value ?? 0) / (neighbor?.value ?? 1) - 1.5) < 1e-4)
    }
}
