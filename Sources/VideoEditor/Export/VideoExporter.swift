import AppCore
import AVFoundation
import Foundation

/// What an export produced. The app can record it in the capture history.
public struct VideoExportResult: Sendable, Equatable {
    public var url: URL
    public var format: ExportFormat
    public var sourceURL: URL
    /// Seconds.
    public var duration: Double
    public var pixelSize: CGSize
    public var byteCount: Int64
}

/// MP4 export (VE-8, VE-9) via `AVAssetReader` → `AVAssetWriter`, which (unlike
/// `AVAssetExportSession`) lets us set the H.264 bitrate for the quality
/// presets, so the size estimate shown beforehand is meaningful.
public enum VideoExporter {
    /// Exports `project` to `url` (overwritten). `progress` (0…1) is called on
    /// an arbitrary queue. Cancelling the calling task cancels the export and
    /// removes the partial file.
    public static func exportMP4(
        source: SourceMedia,
        project: VideoEditProject,
        settings: ExportSettings,
        to url: URL,
        zoomPaths: ZoomPaths = [:],
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> VideoExportResult {
        let signpostID = Log.signposter.makeSignpostID()
        let interval = Log.signposter.beginInterval("exportMP4", id: signpostID)
        defer { Log.signposter.endInterval("exportMP4", interval) }

        let fps = settings.mp4FrameRate(sourceFrameRate: source.frameRate)
        // Loads the tracks and the background, and the cleaned-up voice if the
        // project has one. Making that voice, when it isn't cached, takes the
        // first quarter of the progress.
        let microphone = source.audioTracks.first { $0.role == .microphone }
        let voiceShare = project.voice.map { $0.isActive && microphone != nil && VoiceProcessor.cached(for: source.url, settings: $0) == nil } == true
            ? 0.25 : 0
        let edit = try await CompositionBuilder.build(
            source: source,
            project: project,
            options: .init(
                shortSideCap: settings.mp4ShortSideCap,
                shortSide: settings.mp4ShortSide,
                scale: settings.mp4Scale,
                frameRate: fps,
                zoomPaths: zoomPaths
            ),
            voiceProgress: { progress($0 * voiceShare) }
        )
        let encoding = settings.mp4Encoding
        let bitrate = ExportEstimator.videoBitrate(renderSize: edit.plan.renderSize, fps: fps, bitsPerPixel: encoding.bitsPerPixel)

        try? FileManager.default.removeItem(at: url)
        let job = try MP4WriterJob(edit: edit, url: url, fps: fps, bitrate: bitrate, encoding: encoding,
                                   chapters: project.placedChapters()) {
            progress(voiceShare + (1 - voiceShare) * $0)
        }
        Log.editor.info("MP4 export started: \(Int(edit.plan.renderSize.width))×\(Int(edit.plan.renderSize.height)) @ \(fps) fps, \(Int(bitrate / 1000)) kbps\(settings.optimizeForSharing ? ", optimized for sharing" : "")")
        do {
            try await job.run()
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }

        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        Log.editor.info("MP4 export finished: \(bytes) bytes")
        return VideoExportResult(
            url: url,
            format: .mp4,
            sourceURL: source.url,
            duration: edit.duration,
            pixelSize: edit.plan.renderSize,
            byteCount: bytes
        )
    }
}

/// One reader → writer pass.
///
/// `@unchecked Sendable`: AVAssetReader/Writer and their outputs/inputs aren't
/// `Sendable`, but every access after `init` happens on `queue` (the
/// `requestMediaDataWhenReady` callbacks, `start`, `cancel`, `finish`), so
/// the mutable state is confined to one serial queue.
final class MP4WriterJob: @unchecked Sendable {
    private struct Pass {
        let next: () -> CMSampleBuffer?
        let input: AVAssetWriterInput
        let isVideo: Bool
        var isDone = false
    }

    private let queue = DispatchQueue(label: "com.franklinperez.Pankapture.export.mp4", qos: .userInitiated)
    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    private var passes: [Pass]
    private let duration: Double
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, any Error>?
    private var isCancelled = false
    private var isFinishing = false

    init(
        edit: EditComposition,
        url: URL,
        fps: Int,
        bitrate: Double,
        encoding: MP4Encoding,
        chapters: [PlacedChapter] = [],
        progress: @escaping @Sendable (Double) -> Void
    ) throws {
        self.duration = max(edit.duration, 0.001)
        self.progress = progress
        reader = try AVAssetReader(asset: edit.composition)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        // Video
        let videoTracks = edit.composition.tracks(withMediaType: .video)
        let videoOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: videoTracks,
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        videoOutput.videoComposition = edit.videoComposition
        videoOutput.alwaysCopiesSampleData = false
        let size = edit.plan.renderSize
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(bitrate),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: max(1, Int((Double(fps) * encoding.keyFrameInterval).rounded())),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        videoInput.expectsMediaDataInRealTime = false
        guard reader.canAdd(videoOutput), writer.canAdd(videoInput) else {
            throw VideoEditorError.exportFailed("Video settings not supported")
        }
        reader.add(videoOutput)
        writer.add(videoInput)
        passes = [Pass(next: { videoOutput.copyNextSampleBuffer() }, input: videoInput, isVideo: true)]

        // Audio: every included track mixed down to one stereo AAC track (REC-4).
        let audioTracks = edit.composition.tracks(withMediaType: .audio)
        if edit.hasAudibleAudio, !audioTracks.isEmpty {
            let audioOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            audioOutput.audioMix = edit.audioMix
            audioOutput.audioTimePitchAlgorithm = .spectral
            audioOutput.alwaysCopiesSampleData = false
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: Int(encoding.audioBitrate),
            ])
            audioInput.expectsMediaDataInRealTime = false
            if reader.canAdd(audioOutput), writer.canAdd(audioInput) {
                reader.add(audioOutput)
                writer.add(audioInput)
                passes.append(Pass(next: { audioOutput.copyNextSampleBuffer() }, input: audioInput, isVideo: false))
            }
        }

        // Chapters (CH-3): a disabled text track the video names as its
        // chapter list, which players show as the video's chapters.
        if !chapters.isEmpty, let format = ChapterTrack.formatDescription() {
            let textInput = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: format)
            textInput.marksOutputTrackAsEnabled = false
            textInput.expectsMediaDataInRealTime = false
            let association = AVAssetTrack.AssociationType.chapterList.rawValue
            if writer.canAdd(textInput), videoInput.canAddTrackAssociation(withTrackOf: textInput, type: association) {
                writer.add(textInput)
                videoInput.addTrackAssociation(withTrackOf: textInput, type: association)
                var samples = chapters.compactMap { ChapterTrack.sample($0, format: format) }[...]
                passes.append(Pass(next: { samples.popFirst() }, input: textInput, isVideo: false))
            } else {
                Log.editor.error("The MP4 writer refused a chapter track; exporting without chapters.")
            }
        }
    }

    func run() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async { self.start(continuation) }
            }
        } onCancel: {
            queue.async { self.cancel() }
        }
    }

    private func start(_ continuation: CheckedContinuation<Void, any Error>) {
        self.continuation = continuation
        guard !isCancelled else { return complete(.failure(CancellationError())) }
        guard reader.startReading() else {
            return complete(.failure(VideoEditorError.exportFailed(reader.error?.localizedDescription ?? "Reader failed")))
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            return complete(.failure(VideoEditorError.exportFailed(writer.error?.localizedDescription ?? "Writer failed")))
        }
        writer.startSession(atSourceTime: .zero)
        for index in passes.indices {
            passes[index].input.requestMediaDataWhenReady(on: queue) { [self] in pump(index) }
        }
    }

    private func pump(_ index: Int) {
        guard !passes[index].isDone, continuation != nil else { return }
        let pass = passes[index]
        while pass.input.isReadyForMoreMediaData {
            if isCancelled { return }
            guard let sample = pass.next() else {
                finishPass(index)
                return
            }
            if pass.isVideo {
                let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                if time.isFinite { progress(min(1, max(0, time / duration))) }
            }
            if !pass.input.append(sample) {
                reader.cancelReading()
                let message = writer.error?.localizedDescription ?? "Couldn't write a sample"
                writer.cancelWriting()
                complete(.failure(VideoEditorError.exportFailed(message)))
                return
            }
        }
    }

    private func finishPass(_ index: Int) {
        passes[index].isDone = true
        passes[index].input.markAsFinished()
        guard passes.allSatisfy(\.isDone) else { return }

        if reader.status == .failed {
            let message = reader.error?.localizedDescription ?? "Reading failed"
            writer.cancelWriting()
            complete(.failure(VideoEditorError.exportFailed(message)))
            return
        }
        isFinishing = true
        writer.finishWriting { [self] in
            queue.async { [self] in
                if writer.status == .completed {
                    progress(1)
                    complete(.success(()))
                } else {
                    complete(.failure(VideoEditorError.exportFailed(writer.error?.localizedDescription ?? "Writing failed")))
                }
            }
        }
    }

    private func cancel() {
        // Once every sample is in, let `finishWriting` settle; cancelling the
        // writer mid-finish races its completion and the file cleanup.
        guard !isCancelled, !isFinishing else { return }
        isCancelled = true
        if reader.status == .reading { reader.cancelReading() }
        if writer.status == .writing { writer.cancelWriting() }
        complete(.failure(CancellationError()))
    }

    private func complete(_ result: Result<Void, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }
}

/// QuickTime-style chapter samples: 3GPP timed text, one sample per
/// chapter holding its title (a 16-bit length, then UTF-8).
enum ChapterTrack {
    static func formatDescription() -> CMFormatDescription? {
        let black: [String: Any] = [
            kCMTextFormatDescriptionColor_Red as String: 0, kCMTextFormatDescriptionColor_Green as String: 0,
            kCMTextFormatDescriptionColor_Blue as String: 0, kCMTextFormatDescriptionColor_Alpha as String: 255,
        ]
        let extensions: [String: Any] = [
            kCMTextFormatDescriptionExtension_DisplayFlags as String: 0,
            kCMTextFormatDescriptionExtension_BackgroundColor as String: black,
            kCMTextFormatDescriptionExtension_DefaultTextBox as String: [
                kCMTextFormatDescriptionRect_Top as String: 0, kCMTextFormatDescriptionRect_Left as String: 0,
                kCMTextFormatDescriptionRect_Bottom as String: 0, kCMTextFormatDescriptionRect_Right as String: 0,
            ],
            kCMTextFormatDescriptionExtension_DefaultStyle as String: [
                kCMTextFormatDescriptionStyle_StartChar as String: 0, kCMTextFormatDescriptionStyle_EndChar as String: 0,
                kCMTextFormatDescriptionStyle_Font as String: 1, kCMTextFormatDescriptionStyle_FontFace as String: 0,
                kCMTextFormatDescriptionStyle_FontSize as String: 12, kCMTextFormatDescriptionStyle_ForegroundColor as String: black,
            ],
            kCMTextFormatDescriptionExtension_HorizontalJustification as String: 0,
            kCMTextFormatDescriptionExtension_VerticalJustification as String: 0,
            kCMTextFormatDescriptionExtension_FontTable as String: ["1": "Sans-Serif"],
        ]
        var format: CMFormatDescription?
        let status = CMFormatDescriptionCreate(allocator: kCFAllocatorDefault, mediaType: kCMMediaType_Text,
                                               mediaSubType: kCMTextFormatType_3GText,
                                               extensions: extensions as CFDictionary, formatDescriptionOut: &format)
        return status == noErr ? format : nil
    }

    static func sample(_ chapter: PlacedChapter, format: CMFormatDescription) -> CMSampleBuffer? {
        let text = Array(chapter.title.utf8.prefix(1024))
        var bytes = [UInt8(text.count >> 8), UInt8(text.count & 0xFF)] + text
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: bytes.count, flags: 0, blockBufferOut: &block) == noErr,
              let block,
              CMBlockBufferReplaceDataBytes(with: &bytes, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: chapter.end - chapter.start, preferredTimescale: 600),
                                        presentationTimeStamp: CMTime(seconds: chapter.start, preferredTimescale: 600),
                                        decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil,
                                   refcon: nil, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                   sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                   sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}

/// The shareable copy of a recording whose webcam is its own track (ADR-25):
/// the webcam drawn where the bubble was, nothing else changed.
public enum CameraComposite {
    /// Exports `sourceURL` to `destination` at the recording's frame rate,
    /// high quality. `resolution` sizes it down (never up): the encode time
    /// scales with the pixel count, so smaller copies are ready sooner.
    public static func export(
        recordingAt sourceURL: URL,
        to destination: URL,
        resolution: ExportResolution = .original,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> VideoExportResult {
        let source = try await SourceMedia.load(url: sourceURL)
        let project = VideoEditProject.initial(for: source)
        let sourceShortSide = min(source.size.width, source.size.height)
        let size = resolution.shortSide.map { $0 < sourceShortSide } == true ? resolution : .original
        let settings = ExportSettings(format: .mp4, resolution: size, quality: .high, frameRate: .original)
        return try await VideoExporter.exportMP4(source: source, project: project, settings: settings, to: destination, progress: progress)
    }
}
