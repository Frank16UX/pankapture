import Accelerate
import AppCore
import AVFoundation
import Foundation

/// Lines up a clip filmed at the same time as a recording by matching their
/// sound (PRD MD-5, ADR-51): onset envelopes cross-correlated with FFTs give
/// the offset to 10 ms, a waveform match within ±20 ms refines it to well
/// under a frame, and long clips are measured again near their end to
/// correct clock drift.
public enum SoundSync {
    public struct Match: Sendable, Equatable {
        /// Reference seconds where the clip's first sample sits (negative
        /// when the clip started first).
        public var offset: Double
        /// The main correlation peak over the best one more than 0.5 s away.
        public var confidence: Double
        /// Clip seconds per reference second: 1, or a clock-drift correction.
        public var rate: Double

        public init(offset: Double, confidence: Double, rate: Double = 1) {
            self.offset = offset
            self.confidence = confidence
            self.rate = rate
        }

        /// Sure enough to apply (ADR-51).
        public var isMatched: Bool { confidence >= SoundSync.minimumConfidence }
    }

    public static let sampleRate = 16_000.0
    /// Onset envelope frames per second.
    public static let envelopeRate = 100.0
    public static let minimumConfidence = 3.0
    /// Clips longer than this are checked for clock drift.
    public static let driftCheckDuration = 600.0
    /// A competing peak must be this far from the main one (seconds).
    static let peakSeparation = 0.5
    /// The waveform match searches this far around the envelope's offset (seconds).
    static let refineReach = 0.02
    /// How much waveform the drift windows compare (seconds): short enough
    /// that drift within it (1.5 ms at 300 ppm) stays under a voice's pitch
    /// period, or a neighboring cycle can win.
    static let driftRefineSpan = 5.0
    static let frameSize = 512

    static var hop: Int { Int(sampleRate / envelopeRate) }

    // MARK: Matching

    /// Where `clip` sits in `reference` (both mono at `sampleRate`), or `nil`
    /// when either is too short to compare. Check `isMatched` before use.
    /// - Parameter frameDuration: drift under half a frame is left alone.
    public static func match(reference: [Float], clip: [Float], frameDuration: Double = 1.0 / 30,
                             driftCheckDuration: Double = SoundSync.driftCheckDuration) -> Match? {
        let signpostID = Log.signposter.makeSignpostID()
        let interval = Log.signposter.beginInterval("soundSync", id: signpostID)
        defer { Log.signposter.endInterval("soundSync", interval) }

        let referenceEnvelope = onsetEnvelope(reference)
        let clipEnvelope = onsetEnvelope(clip)
        guard referenceEnvelope.count >= 16, clipEnvelope.count >= 16,
              let coarse = coarseLag(reference: referenceEnvelope, clip: clipEnvelope) else { return nil }
        let lag = refine(reference: reference, clip: clip, around: Double(coarse.lag * hop), window: 0..<clip.count).lag
        var match = Match(offset: lag / sampleRate, confidence: coarse.confidence)

        // Long takes: measure near the start and near the end of the part
        // both heard; the clock difference between the two becomes a rate
        // (ADR-51). Windows stay a little inside that part, so neither runs
        // past the recording's ends when the clip started first or stopped
        // last.
        let whole = Int(lag.rounded())
        let margin = Int(2 * sampleRate)
        let first = max(0, -whole) + margin
        let last = min(clip.count, reference.count - whole) - margin
        let overlap = Double(last - first + 2 * margin) / sampleRate
        let length = min((last - first) / 4, Int(120 * sampleRate))
        if overlap > driftCheckDuration, length >= Int(sampleRate),
           let start = localLag(reference: reference, clip: clip, window: first..<(first + length), around: lag),
           let end = localLag(reference: reference, clip: clip, window: (last - length)..<last, around: lag) {
            // Clip samples measured, and where each sits in the reference.
            let mediaSpan = end.middle - start.middle
            let referenceSpan = (end.lag + end.middle) - (start.lag + start.middle)
            let drift = (referenceSpan - mediaSpan) / sampleRate
            if abs(drift) > frameDuration / 2, referenceSpan > 0, mediaSpan > 0 {
                let rate = mediaSpan / referenceSpan
                match.rate = rate
                // Clip sample 0, extrapolated back from the head's middle.
                match.offset = (start.lag + start.middle - start.middle / rate) / sampleRate
            }
        }
        return match
    }

    /// A waveform match: where clip sample 0 sits in the reference
    /// (samples, fractional), measured around clip sample `middle`.
    struct Alignment: Equatable {
        var lag: Double
        var middle: Double
    }

    /// The envelope lag (frames; clip frame n at reference frame n + lag)
    /// with the strongest correlation, and how far it stands out.
    static func coarseLag(reference: [Float], clip: [Float]) -> (lag: Int, confidence: Double)? {
        let correlation = crossCorrelation(normalized(reference), normalized(clip))
        guard let best = correlation.max(by: { $0.value < $1.value }), best.value > 0 else { return nil }
        let separation = Int(peakSeparation * envelopeRate)
        let rival = correlation.lazy.filter { abs($0.lag - best.lag) > separation }.map(\.value).max() ?? 0
        let confidence = rival > 0 ? Double(best.value / rival) : 99
        return (best.lag, min(99, confidence))
    }

    /// Where clip sample 0 sits in the reference, matching only `window` of
    /// the clip near `around`: first within ±1 s on envelopes, then on short
    /// pieces of the waveform.
    static func localLag(reference: [Float], clip: [Float], window: Range<Int>, around: Double) -> Alignment? {
        let piece = Array(clip[window])
        let expected = around + Double(window.lowerBound)
        let reach = Int(sampleRate)
        let lower = max(0, Int(expected) - reach)
        let upper = min(reference.count, Int(expected) + piece.count + reach)
        guard upper - lower > piece.count else { return nil }
        let referenceEnvelope = normalized(onsetEnvelope(Array(reference[lower..<upper])))
        let pieceEnvelope = normalized(onsetEnvelope(piece))
        guard !pieceEnvelope.isEmpty, referenceEnvelope.count >= pieceEnvelope.count else { return nil }
        var best: (lag: Int, value: Float) = (0, -.infinity)
        referenceEnvelope.withUnsafeBufferPointer { buffer in
            for lag in 0...(referenceEnvelope.count - pieceEnvelope.count) {
                let value = vDSP.dot(UnsafeBufferPointer(rebasing: buffer[lag..<(lag + pieceEnvelope.count)]), pieceEnvelope)
                if value > best.value { best = (lag, value) }
            }
        }
        let coarse = Double(lower + best.lag * hop - window.lowerBound)
        // Three short pieces across the middle of the window, each with its
        // own middle; the median rejects one that locked onto a neighboring
        // cycle.
        let span = Int(driftRefineSpan * sampleRate)
        let center = (window.lowerBound + window.upperBound) / 2
        let pieces = [-1, 0, 1].compactMap { step -> Alignment? in
            let from = max(window.lowerBound, center + step * span - span / 2)
            let to = min(window.upperBound, center + step * span + span / 2)
            guard to - from > span / 2 else { return nil }
            return refine(reference: reference, clip: clip, around: coarse, window: from..<to, span: driftRefineSpan)
        }
        guard !pieces.isEmpty else {
            return refine(reference: reference, clip: clip, around: coarse, window: window, span: driftRefineSpan)
        }
        return pieces.sorted { $0.lag < $1.lag }[pieces.count / 2]
    }

    /// Refines `around` (reference samples where clip sample 0 sits) by
    /// correlating the waveforms within ±`refineReach`, using up to `span`
    /// seconds in the middle of the overlap inside `window`. Polarity
    /// doesn't matter: two microphones can be wired either way.
    static func refine(reference: [Float], clip: [Float], around: Double, window: Range<Int>, span: Double = 20) -> Alignment {
        let reach = Int(refineReach * sampleRate)
        let lag = Int(around.rounded())
        // Clip samples n with n + lag ± reach inside the reference.
        let first = max(window.lowerBound, -lag + reach)
        let last = min(window.upperBound, reference.count - lag - reach)
        let available = last - first
        let unrefined = Alignment(lag: around, middle: Double(window.lowerBound + window.upperBound) / 2)
        guard available > reach * 4 else { return unrefined }
        let length = min(available, Int(span * sampleRate))
        let start = first + (available - length) / 2
        let middle = Double(start) + Double(length) / 2
        let piece = Array(clip[start..<(start + length)])
        var scores: [Float] = []
        scores.reserveCapacity(2 * reach + 1)
        reference.withUnsafeBufferPointer { buffer in
            for shift in -reach...reach {
                let from = start + lag + shift
                scores.append(abs(vDSP.dot(UnsafeBufferPointer(rebasing: buffer[from..<(from + length)]), piece)))
            }
        }
        guard let peak = scores.indices.max(by: { scores[$0] < scores[$1] }) else { return unrefined }
        // Parabolic interpolation between the neighboring scores.
        var fraction = 0.0
        if peak > 0, peak < scores.count - 1 {
            let (left, middle, right) = (Double(scores[peak - 1]), Double(scores[peak]), Double(scores[peak + 1]))
            let denominator = left - 2 * middle + right
            if abs(denominator) > 1e-12 { fraction = 0.5 * (left - right) / denominator }
        }
        return Alignment(lag: Double(lag + peak - reach) + fraction, middle: middle)
    }

    // MARK: Signals

    /// Onset strength at `envelopeRate`: spectral flux, the summed increase
    /// of log magnitudes from one 32 ms frame to the next.
    static func onsetEnvelope(_ samples: [Float]) -> [Float] {
        let size = frameSize
        guard samples.count >= size,
              let dft = try? vDSP.DiscreteFourierTransform(count: size, direction: .forward, transformType: .complexComplex, ofType: Float.self)
        else { return [] }
        let frames = (samples.count - size) / hop + 1
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
        let zeros = [Float](repeating: 0, count: size)
        var frame = [Float](repeating: 0, count: size)
        var real = [Float](repeating: 0, count: size)
        var imaginary = [Float](repeating: 0, count: size)
        var previous = [Float](repeating: 0, count: size / 2)
        var envelope = [Float](repeating: 0, count: frames)
        samples.withUnsafeBufferPointer { buffer in
            for index in 0..<frames {
                let start = index * hop
                vDSP.multiply(UnsafeBufferPointer(rebasing: buffer[start..<(start + size)]), window, result: &frame)
                dft.transform(inputReal: frame, inputImaginary: zeros, outputReal: &real, outputImaginary: &imaginary)
                let power = vDSP.add(vDSP.square(real[0..<(size / 2)]), vDSP.square(imaginary[0..<(size / 2)]))
                let magnitude = vForce.log1p(vDSP.multiply(1000, vForce.sqrt(power)))
                let rise = vDSP.clip(vDSP.subtract(magnitude, previous), to: 0...Float.greatestFiniteMagnitude)
                envelope[index] = index == 0 ? 0 : vDSP.sum(rise)
                previous = magnitude
            }
        }
        return envelope
    }

    /// Zero mean, unit deviation (all zeros if flat).
    static func normalized(_ values: [Float]) -> [Float] {
        guard !values.isEmpty else { return values }
        let mean = vDSP.mean(values)
        let centered = vDSP.add(-mean, values)
        let deviation = sqrt(vDSP.meanSquare(centered))
        return deviation > 1e-9 ? vDSP.divide(centered, deviation) : [Float](repeating: 0, count: values.count)
    }

    /// Full cross-correlation through FFTs: for each lag, `Σ a[n + lag] · b[n]`.
    static func crossCorrelation(_ a: [Float], _ b: [Float]) -> [(lag: Int, value: Float)] {
        var count = 16
        while count < a.count + b.count { count *= 2 }
        guard let forward = try? vDSP.DiscreteFourierTransform(count: count, direction: .forward, transformType: .complexComplex, ofType: Float.self),
              let inverse = try? vDSP.DiscreteFourierTransform(count: count, direction: .inverse, transformType: .complexComplex, ofType: Float.self)
        else { return [] }
        let zeros = [Float](repeating: 0, count: count)
        func spectrum(_ values: [Float]) -> (real: [Float], imaginary: [Float]) {
            let padded = values + [Float](repeating: 0, count: count - values.count)
            var real = [Float](repeating: 0, count: count)
            var imaginary = [Float](repeating: 0, count: count)
            forward.transform(inputReal: padded, inputImaginary: zeros, outputReal: &real, outputImaginary: &imaginary)
            return (real, imaginary)
        }
        let (ar, ai) = spectrum(a)
        let (br, bi) = spectrum(b)
        // A · conj(B)
        let productReal = vDSP.add(vDSP.multiply(ar, br), vDSP.multiply(ai, bi))
        let productImaginary = vDSP.subtract(vDSP.multiply(ai, br), vDSP.multiply(ar, bi))
        var real = [Float](repeating: 0, count: count)
        var imaginary = [Float](repeating: 0, count: count)
        inverse.transform(inputReal: productReal, inputImaginary: productImaginary, outputReal: &real, outputImaginary: &imaginary)
        // Positive lags first, then the negative ones wrapped to the end.
        var result: [(lag: Int, value: Float)] = []
        result.reserveCapacity(a.count + b.count - 1)
        for lag in -(b.count - 1)..<a.count {
            result.append((lag, real[lag >= 0 ? lag : count + lag]))
        }
        return result
    }

    // MARK: Decoding

    /// Sound decoded for matching, at `sampleRate`, mono.
    public struct Audio: Sendable {
        public var samples: [Float]
        /// Media seconds of the first sample.
        public var startTime: Double

        public init(samples: [Float], startTime: Double) {
            self.samples = samples
            self.startTime = startTime
        }

        public var duration: Double { Double(samples.count) / SoundSync.sampleRate }
    }

    public enum Failure: LocalizedError {
        case noAudio
        case readFailed(String)

        public var errorDescription: String? {
            switch self {
            case .noAudio: "The clip has no sound to match."
            case let .readFailed(detail): "The sound couldn't be read: \(detail)"
            }
        }
    }

    /// A recording's microphone track (`MicrophoneAudio`'s choice).
    public static func decodeMicrophone(of url: URL) async throws -> Audio {
        try await withBlockingExecutor(label: "com.franklinperez.Pankapture.sync.microphone") {
            let asset = AVURLAsset(url: url)
            let (track, _) = try await MicrophoneAudio.microphoneTrack(in: asset)
            return try await decode(asset: asset, track: track)
        }
    }

    /// A clip's first audio track.
    public static func decodeClip(_ url: URL) async throws -> Audio {
        try await withBlockingExecutor(label: "com.franklinperez.Pankapture.sync.clip") {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure.noAudio }
            return try await decode(asset: asset, track: track)
        }
    }

    private static func decode(asset: AVURLAsset, track: AVAssetTrack) async throws -> Audio {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.readFailed("unsupported audio format") }
        reader.add(output)
        guard reader.startReading() else { throw Failure.readFailed(reader.error?.localizedDescription ?? "unknown") }
        var samples: [Float] = []
        var startTime: Double?
        while let buffer = output.copyNextSampleBuffer() {
            if startTime == nil {
                let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
                startTime = time.isFinite ? time : 0
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            chunk.withUnsafeMutableBytes { bytes in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
            }
            samples += chunk
        }
        if reader.status == .failed { throw Failure.readFailed(reader.error?.localizedDescription ?? "unknown") }
        guard !samples.isEmpty else { throw Failure.noAudio }
        return Audio(samples: samples, startTime: startTime ?? 0)
    }
}
