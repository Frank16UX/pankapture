import AppCore
import AVFoundation
import CoreImage
import Foundation
import UniformTypeIdentifiers
import VideoToolbox

/// One quality level of a shared video (SHARING §4).
public struct HLSRung: Codable, Hashable, Sendable {
    /// "1080p": named by the shorter side.
    public var name: String
    public var width: Int
    public var height: Int
    public var frameRate: Int
    /// Bits per second.
    public var averageBitrate: Int
    public var peakBitrate: Int

    public var shortSide: Int { min(width, height) }
}

/// What a finished rung holds, for its playlist and the site's master
/// playlist.
public struct HLSRendition: Codable, Hashable, Sendable {
    public var name: String
    public var width: Int
    public var height: Int
    public var frameRate: Int
    /// Peak segment bitrate, bits per second (`BANDWIDTH`).
    public var bandwidth: Int
    /// Over the whole video (`AVERAGE-BANDWIDTH`).
    public var averageBandwidth: Int
    /// `CODECS`, e.g. "avc1.640028,mp4a.40.2".
    public var codecs: String
    public var segmentDurations: [Double]
}

/// A file the ladder wrote, relative to its folder ("1080p/00003.m4s").
public struct ShareFile: Hashable, Sendable {
    public var path: String
    public var url: URL
}

/// The HLS versions of an edited video (PRD SH-2, SH-8; ADR-54): one render
/// pass at the top version's size, scaled into one hardware H.264 session
/// per version, with a keyframe forced at every segment boundary so the
/// versions switch cleanly. `AVAssetWriter` cuts Apple HLS fMP4 segments,
/// and each version's media playlist is written here.
public enum HLSLadder {
    public static let segmentDuration: Double = 6
    /// Shorter side → average bitrate at ≤ 30 fps and above it (SHARING §4).
    static let table: [(short: Int, low: Int, high: Int)] = [
        (2160, 11_000_000, 15_000_000), (1440, 5_000_000, 6_600_000), (1080, 2_800_000, 3_700_000),
        (720, 1_250_000, 1_250_000), (480, 550_000, 550_000),
    ]
    /// Versions below 1080p play at no more than this frame rate.
    static let smallFrameRateCap = 30
    public static let audioBitrate = 96_000

    /// The versions for an edited canvas of `canvas` at `frameRate`: every
    /// standard one no bigger than the canvas (none above `highest`), and
    /// the canvas itself when it's smaller than 480p.
    public static func rungs(canvas: CGSize, frameRate: Int, highest: Int = 2160) -> [HLSRung] {
        let canvasShort = Int(min(canvas.width, canvas.height).rounded())
        let longRatio = Double(max(canvas.width, canvas.height)) / Double(max(1, min(canvas.width, canvas.height)))
        let landscape = canvas.width >= canvas.height
        func rung(short: Int, low: Int, high: Int) -> HLSRung {
            let short = even(Double(short))
            let long = even(Double(short) * longRatio)
            let fps = short >= 1080 ? min(frameRate, 60) : min(frameRate, smallFrameRateCap)
            // The table assumes 16:9; other shapes scale with their pixels.
            let pixels = Double(short * long) / (Double(short) * Double(short) * 16 / 9)
            let average = Int(Double(fps > 30 ? high : low) * pixels)
            return HLSRung(name: "\(short)p", width: landscape ? long : short, height: landscape ? short : long,
                           frameRate: fps, averageBitrate: average, peakBitrate: average * 2)
        }
        var result = table.filter { $0.short <= highest && $0.short <= canvasShort + 2 }.map { rung(short: $0.short, low: $0.low, high: $0.high) }
        if result.isEmpty, let smallest = table.last {
            result = [rung(short: min(canvasShort, smallest.short), low: smallest.low, high: smallest.high)]
        }
        return result
    }

    static func even(_ value: Double) -> Int { max(2, Int((value / 2).rounded()) * 2) }

    /// A version's media playlist (VOD, fMP4).
    public static func mediaPlaylist(segmentDurations: [Double]) -> String {
        let target = Int((segmentDurations.max() ?? segmentDuration).rounded(.up))
        var text = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:\(target)
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MAP:URI="init.mp4"

        """
        for (index, duration) in segmentDurations.enumerated() {
            text += String(format: "#EXTINF:%.3f,\n", duration) + segmentName(index + 1) + "\n"
        }
        return text + "#EXT-X-ENDLIST\n"
    }

    static func segmentName(_ number: Int) -> String { String(format: "%05d.m4s", number) }

    /// "avc1.PPCCLL" from the encoder's `avcC`.
    static func videoCodec(_ format: CMFormatDescription) -> String {
        if let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            as? [String: Any], let avcC = atoms["avcC"] as? Data, avcC.count >= 4 {
            let bytes = [UInt8](avcC)
            return String(format: "avc1.%02x%02x%02x", bytes[1], bytes[2], bytes[3])
        }
        return "avc1.640028"
    }
}

/// Scrub previews (SHARING §4): one small frame every few seconds, tiled
/// into JPEG sprite sheets with a WebVTT index.
public struct PreviewOptions: Sendable {
    public var interval: Double = 5
    public var width = 160
    public var columns = 10
    public var rows = 10

    public init() {}
}

/// Encodes the ladder. `@unchecked Sendable`: the sound reader is set up in
/// `run()` before the pass starts and the encode loop runs on one dedicated
/// queue; the only state touched elsewhere (the encoders' output, the
/// writers' segment callbacks and the cancel flag) sits behind `lock`.
public final class HLSLadderEncoder: @unchecked Sendable {
    public enum Failure: LocalizedError {
        case setup(String)
        case encoding(String)
        case stalled

        public var errorDescription: String? {
            switch self {
            case .setup(let detail): "The shared video couldn't be prepared: \(detail)"
            case .encoding(let detail): "Encoding the shared video failed: \(detail)"
            case .stalled: "Encoding the shared video stopped making progress."
            }
        }
    }

    private final class Rung: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
        let spec: HLSRung
        let folder: URL
        let session: VTCompressionSession
        let transfer: VTPixelTransferSession
        var writer: AVAssetWriter?
        var videoInput: AVAssetWriterInput?
        var audioInput: AVAssetWriterInput?
        var codec = "avc1.640028"
        /// Encoded frames waiting for the writer (filled on the encoder's thread).
        var encoded: [CMSampleBuffer] = []
        var audio: [CMSampleBuffer] = []
        var nextFrameTime = 0.0
        var lastBoundary = -1
        /// The segment being written (its index from the start, 6 s each).
        var segment = 0
        var segmentDurations: [Double] = []
        var segmentBytes: [Int] = []
        var encodeError: OSStatus?
        let lock: NSLock
        let onFile: @Sendable (ShareFile) -> Void

        init(spec: HLSRung, folder: URL, session: VTCompressionSession, transfer: VTPixelTransferSession, lock: NSLock,
             onFile: @escaping @Sendable (ShareFile) -> Void) {
            self.spec = spec
            self.folder = folder
            self.session = session
            self.transfer = transfer
            self.lock = lock
            self.onFile = onFile
        }

        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType: AVAssetSegmentType,
                         segmentReport: AVAssetSegmentReport?) {
            let name: String
            lock.lock()
            if segmentType == .initialization {
                name = "init.mp4"
            } else {
                let video = segmentReport?.trackReports.first { $0.mediaType == .video }
                let duration = video?.duration.seconds ?? HLSLadder.segmentDuration
                segmentDurations.append(duration.isFinite ? duration : HLSLadder.segmentDuration)
                segmentBytes.append(segmentData.count)
                name = HLSLadder.segmentName(segmentDurations.count)
            }
            lock.unlock()
            let url = folder.appendingPathComponent(name)
            do {
                try segmentData.write(to: url)
                onFile(ShareFile(path: "\(spec.name)/\(name)", url: url))
            } catch {
                Log.editor.error("Couldn't write \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private let queue = DispatchQueue(label: "com.franklinperez.Pankapture.share.hls", qos: .userInitiated)
    private let lock = NSLock()
    private let edit: EditComposition
    private let specs: [HLSRung]
    private let directory: URL
    private let previews: PreviewOptions?
    private let onFile: @Sendable (ShareFile) -> Void
    private let progress: @Sendable (Double) -> Void
    private var isCancelled = false
    private var soundReader: AVAssetReader?
    private var soundOutput: AVAssetReaderTrackOutput?
    private let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// - Parameters:
    ///   - edit: built at the top rung's size and frame rate.
    ///   - directory: each rung gets a folder in it; previews go in `previews/`.
    ///   - onFile: called as each file is complete, on any thread.
    public init(edit: EditComposition, rungs: [HLSRung], directory: URL, previews: PreviewOptions? = PreviewOptions(),
                onFile: @escaping @Sendable (ShareFile) -> Void = { _ in }, progress: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.edit = edit
        self.specs = rungs
        self.directory = directory
        self.previews = previews
        self.onFile = onFile
        self.progress = progress
    }

    /// Encodes every rung; returns them in the order given.
    public func run() async throws -> [HLSRendition] {
        try await withTaskCancellationHandler {
            // The segment writers can only pass sound through, so it's
            // encoded once first, then shared by every rung.
            let sound = try await onQueue { try self.encodeSound() }
            defer { if let sound { try? FileManager.default.removeItem(at: sound) } }
            if let sound {
                let asset = AVURLAsset(url: sound)
                if let track = try await asset.loadTracks(withMediaType: .audio).first {
                    let reader = try AVAssetReader(asset: asset)
                    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                    output.alwaysCopiesSampleData = false
                    guard reader.canAdd(output) else { throw Failure.setup("the sound can't be read") }
                    reader.add(output)
                    (soundReader, soundOutput) = (reader, output)
                }
            }
            return try await onQueue { try self.encode() }
        } onCancel: {
            lock.withLock { isCancelled = true }
        }
    }

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    private var cancelled: Bool { lock.withLock { isCancelled } }

    // MARK: The pass

    private func encode() throws -> [HLSRendition] {
        let signpostID = Log.signposter.makeSignpostID()
        let interval = Log.signposter.beginInterval("hlsLadder", id: signpostID)
        defer { Log.signposter.endInterval("hlsLadder", interval) }

        let rungs = try specs.map(makeRung)
        defer {
            for rung in rungs {
                VTCompressionSessionInvalidate(rung.session)
                VTPixelTransferSessionInvalidate(rung.transfer)
            }
        }
        let reader = try AVAssetReader(asset: edit.composition)
        let videoOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: edit.composition.tracks(withMediaType: .video),
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        videoOutput.videoComposition = edit.videoComposition
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw Failure.setup("the video can't be read") }
        reader.add(videoOutput)
        guard reader.startReading() else { throw Failure.setup(reader.error?.localizedDescription ?? "reading failed") }
        defer { if reader.status == .reading { reader.cancelReading() } }

        let audioOutput = soundOutput
        if let soundReader, !soundReader.startReading() {
            throw Failure.setup(soundReader.error?.localizedDescription ?? "the sound can't be read")
        }
        defer { if let soundReader, soundReader.status == .reading { soundReader.cancelReading() } }
        var pendingAudio = audioOutput?.copyNextSampleBuffer()
        let audioFormat = pendingAudio.flatMap(CMSampleBufferGetFormatDescription)
        var audioDone = pendingAudio == nil

        let duration = max(edit.duration, 0.001)
        let previewSheets = previews.map {
            PreviewSheetWriter(options: $0, folder: directory.appendingPathComponent("previews", isDirectory: true),
                               duration: duration, onFile: onFile)
        }
        var nextPreview = 0.0
        while let frame = videoOutput.copyNextSampleBuffer() {
            if cancelled { throw CancellationError() }
            guard let pixels = CMSampleBufferGetImageBuffer(frame) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(frame)
            let seconds = time.seconds

            // Sound up to half a second past this frame, for every rung.
            while !audioDone {
                let sample = pendingAudio ?? audioOutput?.copyNextSampleBuffer()
                pendingAudio = nil
                guard let sample else { audioDone = true; break }
                guard CMSampleBufferGetPresentationTimeStamp(sample).seconds <= seconds + 0.5 else { pendingAudio = sample; break }
                lock.withLock { for rung in rungs { rung.audio.append(sample) } }
            }

            for rung in rungs where seconds + 1e-4 >= rung.nextFrameTime {
                rung.nextFrameTime = seconds + 1 / Double(rung.spec.frameRate) - 1e-4
                try encodeFrame(pixels, at: time, into: rung)
                if rung.writer == nil { try startWriter(rung, audioFormat: audioFormat) }
            }
            for rung in rungs { try drain(rung, untilBacklogBelow: 6) }

            if let previews, let previewSheets, seconds + 1e-4 >= nextPreview {
                if let image = thumbnail(pixels, width: previews.width) { try previewSheets.add(image) }
                nextPreview += previews.interval
            }
            progress(min(0.99, seconds / duration))
        }
        if reader.status == .failed { throw Failure.encoding(reader.error?.localizedDescription ?? "reading failed") }
        if cancelled { throw CancellationError() }

        if let pendingAudio { lock.withLock { for rung in rungs { rung.audio.append(pendingAudio) } } }
        while !audioDone, let sample = audioOutput?.copyNextSampleBuffer() {
            lock.withLock { for rung in rungs { rung.audio.append(sample) } }
        }
        for rung in rungs {
            VTCompressionSessionCompleteFrames(rung.session, untilPresentationTimeStamp: .invalid)
            try drain(rung, untilBacklogBelow: 1, final: true)
            rung.videoInput?.markAsFinished()
            rung.audioInput?.markAsFinished()
        }
        for rung in rungs { try finish(rung) }

        let renditions = try rungs.map { rung -> HLSRendition in
            let (durations, bytes) = lock.withLock { (rung.segmentDurations, rung.segmentBytes) }
            let playlist = rung.folder.appendingPathComponent("index.m3u8")
            try HLSLadder.mediaPlaylist(segmentDurations: durations).write(to: playlist, atomically: true, encoding: .utf8)
            onFile(ShareFile(path: "\(rung.spec.name)/index.m3u8", url: playlist))
            let peak = zip(durations, bytes).map { Double($1 * 8) / max($0, 0.1) }.max() ?? Double(rung.spec.peakBitrate)
            let total = durations.reduce(0, +)
            return HLSRendition(
                name: rung.spec.name, width: rung.spec.width, height: rung.spec.height, frameRate: rung.spec.frameRate,
                bandwidth: Int(peak.rounded(.up)), averageBandwidth: Int((Double(bytes.reduce(0, +) * 8) / max(total, 0.1)).rounded(.up)),
                codecs: rung.codec + (audioFormat == nil ? "" : ",mp4a.40.2"), segmentDurations: durations
            )
        }
        try previewSheets?.finish()
        progress(1)
        return renditions
    }

    /// The edit's sound as AAC in a temporary file, or nil when it's silent.
    private func encodeSound() throws -> URL? {
        let tracks = edit.composition.tracks(withMediaType: .audio)
        guard edit.hasAudibleAudio, !tracks.isEmpty else { return nil }
        let reader = try AVAssetReader(asset: edit.composition)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.audioMix = edit.audioMix
        output.audioTimePitchAlgorithm = .spectral
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pankapture-sound-\(UUID().uuidString).m4a")
        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: HLSLadder.audioBitrate,
        ])
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw Failure.setup("the sound can't be encoded") }
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            throw Failure.setup((reader.error ?? writer.error)?.localizedDescription ?? "the sound can't be encoded")
        }
        writer.startSession(atSourceTime: .zero)
        do {
            while let sample = output.copyNextSampleBuffer() {
                var idle = Date()
                while !input.isReadyForMoreMediaData {
                    if cancelled { throw CancellationError() }
                    if writer.status == .failed { throw Failure.encoding(writer.error?.localizedDescription ?? "the sound failed") }
                    if Date().timeIntervalSince(idle) > 60 { throw Failure.stalled }
                    usleep(500)
                }
                idle = Date()
                guard input.append(sample) else { throw Failure.encoding(writer.error?.localizedDescription ?? "the sound failed") }
            }
            if reader.status == .failed { throw Failure.encoding(reader.error?.localizedDescription ?? "the sound can't be read") }
            input.markAsFinished()
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
            guard writer.status == .completed else { throw Failure.encoding(writer.error?.localizedDescription ?? "the sound failed") }
            return url
        } catch {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    // MARK: Rungs

    private func makeRung(_ spec: HLSRung) throws -> Rung {
        let folder = directory.appendingPathComponent(spec.name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var session: VTCompressionSession?
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: spec.width, kCVPixelBufferHeightKey: spec.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let encoderSpec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(spec.width), height: Int32(spec.height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: encoderSpec,
                                                imageBufferAttributes: attributes as CFDictionary, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { throw Failure.setup("no H.264 encoder for \(spec.name) (\(status))") }
        let keyInterval = Int((HLSLadder.segmentDuration * Double(spec.frameRate)).rounded())
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_H264EntropyMode: kVTH264EntropyMode_CABAC,
            kVTCompressionPropertyKey_AverageBitRate: spec.averageBitrate,
            kVTCompressionPropertyKey_DataRateLimits: [spec.peakBitrate / 8, 1] as CFArray,
            kVTCompressionPropertyKey_ExpectedFrameRate: spec.frameRate,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: keyInterval,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: HLSLadder.segmentDuration,
            // Segments must start on keyframes the encoder can't move.
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
        VTCompressionSessionPrepareToEncodeFrames(session)

        var transfer: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr, let transfer else {
            throw Failure.setup("no scaler for \(spec.name)")
        }
        VTSessionSetProperties(transfer, propertyDictionary: [
            kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_Normal,
            kVTPixelTransferPropertyKey_DestinationColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTPixelTransferPropertyKey_DestinationTransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTPixelTransferPropertyKey_DestinationYCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ] as CFDictionary)
        return Rung(spec: spec, folder: folder, session: session, transfer: transfer, lock: lock, onFile: onFile)
    }

    private func encodeFrame(_ pixels: CVPixelBuffer, at time: CMTime, into rung: Rung) throws {
        guard let pool = VTCompressionSessionGetPixelBufferPool(rung.session) else { throw Failure.encoding("no buffers for \(rung.spec.name)") }
        var scaled: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &scaled) == kCVReturnSuccess, let scaled,
              VTPixelTransferSessionTransferImage(rung.transfer, from: pixels, to: scaled) == noErr
        else { throw Failure.encoding("scaling to \(rung.spec.name) failed") }
        // A keyframe at every segment boundary, in every rung.
        let boundary = Int((time.seconds + 1e-4) / HLSLadder.segmentDuration)
        var frameProperties: CFDictionary?
        if boundary > rung.lastBoundary {
            rung.lastBoundary = boundary
            frameProperties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }
        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(rung.spec.frameRate))
        let status = VTCompressionSessionEncodeFrame(rung.session, imageBuffer: scaled, presentationTimeStamp: time,
                                                     duration: frameDuration, frameProperties: frameProperties,
                                                     infoFlagsOut: nil) { [lock] status, _, sample in
            lock.withLock {
                if status != noErr { rung.encodeError = status } else if let sample { rung.encoded.append(sample) }
            }
        }
        guard status == noErr else { throw Failure.encoding("\(rung.spec.name) refused a frame (\(status))") }
    }

    /// The writer needs the encoder's format, so it starts after the first frame.
    private func startWriter(_ rung: Rung, audioFormat: CMFormatDescription?) throws {
        VTCompressionSessionCompleteFrames(rung.session, untilPresentationTimeStamp: .invalid)
        guard let first = lock.withLock({ rung.encoded.first }), let format = CMSampleBufferGetFormatDescription(first) else {
            throw Failure.encoding("\(rung.spec.name) produced no first frame")
        }
        rung.codec = HLSLadder.videoCodec(format)
        let writer = AVAssetWriter(contentType: UTType(AVFileType.mp4.rawValue) ?? .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        // Indefinite: `drain` cuts each segment at its keyframe.
        writer.preferredOutputSegmentInterval = .indefinite
        writer.delegate = rung
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        video.expectsMediaDataInRealTime = false
        guard writer.canAdd(video) else { throw Failure.setup("the \(rung.spec.name) segments can't take this video") }
        writer.add(video)
        if let audioFormat {
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormat)
            audio.expectsMediaDataInRealTime = false
            guard writer.canAdd(audio) else { throw Failure.setup("the \(rung.spec.name) segments can't take this sound") }
            writer.add(audio)
            rung.audioInput = audio
        }
        guard writer.startWriting() else {
            Log.editor.error("HLS writer for \(rung.spec.name, privacy: .public) didn't start: \(String(describing: writer.error), privacy: .public)")
            throw Failure.setup(writer.error?.localizedDescription ?? "the writer didn't start")
        }
        writer.startSession(atSourceTime: .zero)
        rung.writer = writer
        rung.videoInput = video
    }

    /// Hands queued frames and sound to the writer until fewer than `limit`
    /// frames wait. Both kinds go in together, so the writer can interleave.
    /// The app cuts the segments (the writer passes both tracks through only
    /// then): once both have reached the next boundary, the segment closes
    /// and the keyframe there starts the next one.
    private func drain(_ rung: Rung, untilBacklogBelow limit: Int, final: Bool = false) throws {
        guard let writer = rung.writer, let video = rung.videoInput else { return }
        func segment(_ sample: CMSampleBuffer) -> Int {
            max(0, Int((CMSampleBufferGetPresentationTimeStamp(sample).seconds + 1e-4) / HLSLadder.segmentDuration))
        }
        func next(_ queue: KeyPath<Rung, [CMSampleBuffer]>) -> CMSampleBuffer? { lock.withLock { rung[keyPath: queue].first } }
        var idle = Date()
        while true {
            if cancelled { throw CancellationError() }
            if let error = lock.withLock({ rung.encodeError }) { throw Failure.encoding("\(rung.spec.name) encoder error \(error)") }
            if writer.status == .failed { throw Failure.encoding(writer.error?.localizedDescription ?? "the writer failed") }
            var moved = false
            while video.isReadyForMoreMediaData, let sample = next(\.encoded), segment(sample) <= rung.segment {
                lock.withLock { _ = rung.encoded.removeFirst() }
                guard video.append(sample) else { throw Failure.encoding(writer.error?.localizedDescription ?? "a frame wasn't written") }
                moved = true
            }
            if let audio = rung.audioInput {
                // At the very end, sound past the last frame's segment stays in it.
                let unbounded = final && next(\.encoded) == nil
                while audio.isReadyForMoreMediaData, let sample = next(\.audio), unbounded || segment(sample) <= rung.segment {
                    lock.withLock { _ = rung.audio.removeFirst() }
                    guard audio.append(sample) else { throw Failure.encoding(writer.error?.localizedDescription ?? "sound wasn't written") }
                    moved = true
                }
            } else {
                lock.withLock { rung.audio.removeAll() }
            }
            // Frames are queued after the sound up to half a second past
            // them, so an empty sound queue here means no more before the boundary.
            if let frame = next(\.encoded), segment(frame) > rung.segment,
               rung.audioInput == nil || next(\.audio).map({ segment($0) > rung.segment }) ?? true {
                writer.flushSegment()
                rung.segment = segment(frame)
                moved = true
            }
            let (frames, sound) = lock.withLock { (rung.encoded.count, rung.audio.count) }
            if frames < limit, limit > 1 || sound == 0 { return }
            if moved {
                idle = Date()
            } else {
                if Date().timeIntervalSince(idle) > 60 { throw Failure.stalled }
                usleep(500)
            }
        }
    }

    private func finish(_ rung: Rung) throws {
        guard let writer = rung.writer else { return }
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw Failure.encoding(writer.error?.localizedDescription ?? "\(rung.spec.name) didn't finish") }
    }

    // MARK: Previews

    private func thumbnail(_ pixels: CVPixelBuffer, width: Int) -> CGImage? {
        let image = CIImage(cvPixelBuffer: pixels)
        let scale = Double(width) / image.extent.width
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return ciContext.createCGImage(scaled, from: scaled.extent.integral)
    }

}

/// Tiles scrub previews into `previews/sprite-N.jpg` sheets as they arrive
/// and indexes them in `previews/thumbnails.vtt`. Each sheet is written once
/// it's full, so a long video holds one sheet of frames at a time, not all
/// of them (a four-hour recording has about 2,900).
final class PreviewSheetWriter {
    private let options: PreviewOptions
    private let folder: URL
    private let duration: Double
    private let onFile: @Sendable (ShareFile) -> Void
    private var pending: [CGImage] = []
    private var sheetCount = 0
    private var vtt = "WEBVTT\n"

    private var perSheet: Int { max(1, options.columns * options.rows) }

    init(options: PreviewOptions, folder: URL, duration: Double, onFile: @escaping @Sendable (ShareFile) -> Void) {
        self.options = options
        self.folder = folder
        self.duration = duration
        self.onFile = onFile
    }

    func add(_ frame: CGImage) throws {
        pending.append(frame)
        if pending.count >= perSheet { try writeSheet() }
    }

    /// Writes the last, partial sheet and the index. Nothing without frames.
    func finish() throws {
        if !pending.isEmpty { try writeSheet() }
        guard sheetCount > 0 else { return }
        let index = folder.appendingPathComponent("thumbnails.vtt")
        try vtt.write(to: index, atomically: true, encoding: .utf8)
        onFile(ShareFile(path: "previews/thumbnails.vtt", url: index))
    }

    private func writeSheet() throws {
        if sheetCount == 0 { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let start = sheetCount * perSheet
        let tileWidth = options.width
        let tileHeight = pending[0].height
        let columns = min(options.columns, pending.count)
        let rows = (pending.count + columns - 1) / columns
        guard let context = CGContext(data: nil, width: columns * tileWidth, height: rows * tileHeight, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw HLSLadderEncoder.Failure.encoding("the previews couldn't be drawn") }
        let name = "sprite-\(sheetCount + 1).jpg"
        for (index, frame) in pending.enumerated() {
            let x = index % columns * tileWidth, y = index / columns * tileHeight
            context.draw(frame, in: CGRect(x: x, y: rows * tileHeight - y - tileHeight, width: tileWidth, height: tileHeight))
            let begin = Double(start + index) * options.interval
            let end = min(duration, begin + options.interval)
            vtt += "\n\(ChapterFiles.timestamp(begin)) --> \(ChapterFiles.timestamp(end))\n\(name)#xywh=\(x),\(y),\(tileWidth),\(tileHeight)\n"
        }
        guard let sheet = context.makeImage(), let jpeg = CoverRenderer.jpeg(sheet, quality: 0.7) else {
            throw HLSLadderEncoder.Failure.encoding("the previews couldn't be encoded")
        }
        let url = folder.appendingPathComponent(name)
        try jpeg.write(to: url)
        onFile(ShareFile(path: "previews/\(name)", url: url))
        pending.removeAll(keepingCapacity: true)
        sheetCount += 1
    }
}
