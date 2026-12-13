import AppCore
import AutoEdit
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import VideoEditor

/// Unwraps outside `#require`, whose expansion can't hold a mutating call.
private func unwrap<T>(_ value: T?, sourceLocation: SourceLocation = #_sourceLocation) throws -> T {
    try #require(value, sourceLocation: sourceLocation)
}

/// Imported clips on the recording's time (PRD MD-2–MD-8, ADR-50).
@Suite("Imported clips")
struct MediaClipTests {
    private let movie = MediaItem(kind: .video, fileName: "movie.mov", name: "Phone.mov", duration: 10,
                                  size: CGSize(width: 1920, height: 1080), hasAudio: true)
    private let picture = MediaItem(kind: .picture, fileName: "picture.png", name: "Slide.png", duration: 0,
                                    size: CGSize(width: 800, height: 800))

    private func project(duration: Double = 60) -> VideoEditProject {
        var project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/x.mp4"), sourceDuration: duration)
        project.addMedia(movie)
        project.addMedia(picture)
        return project
    }

    // MARK: Placing

    @Test func clipsArePlacedInTheirLanesFreeSpace() throws {
        var project = project()
        let first = try unwrap(project.addClip(movie, at: 5, role: .screen))
        #expect(first.range == TimeRange(start: 5, end: 15))
        #expect(first.fit == .fit)
        // Inside a clip of the same lane: nothing added.
        let refused = project.addClip(movie, at: 10, role: .fullFrame)
        #expect(refused == nil)
        // Camera clips have their own lane, and turn the camera layer on.
        #expect(project.camera == nil)
        let camera = try unwrap(project.addClip(movie, at: 10, role: .camera))
        #expect(camera.range == TimeRange(start: 10, end: 20))
        #expect(project.camera != nil)
        #expect(project.hasCameraClips)
        // Shortened to fit before the next clip.
        let early = try unwrap(project.addClip(movie, at: 0, role: .screen))
        #expect(early.range == TimeRange(start: 0, end: 5))
    }

    @Test func picturesLastFourSeconds() throws {
        var project = project()
        let clip = try unwrap(project.addClip(picture, at: 2, role: .fullFrame))
        #expect(clip.range == TimeRange(start: 2, end: 2 + MediaClip.pictureDuration))
        #expect(clip.fit == .fill)
    }

    // MARK: Editing

    @Test func trimmingKeepsEachFrameInPlace() throws {
        var project = project()
        let clip = try unwrap(project.addClip(movie, at: 5, role: .screen))
        project.setClipStart(id: clip.id, to: 7)
        var trimmed = try unwrap(project.clip(clip.id))
        #expect(trimmed.range.start == 7)
        #expect(abs(trimmed.offset - 2) < 1e-9)
        #expect(abs(trimmed.mediaTime(atSource: 10) - 5) < 1e-9)
        // The start can't go before the movie's first frame.
        project.setClipStart(id: clip.id, to: 1)
        trimmed = try unwrap(project.clip(clip.id))
        #expect(abs(trimmed.range.start - 5) < 1e-9 && abs(trimmed.offset) < 1e-9)
        // Nor the end past its last.
        project.setClipEnd(id: clip.id, to: 40)
        #expect(project.clip(clip.id)?.range.end == 15)
    }

    @Test func movingStopsAtNeighborsAndTheEnds() throws {
        var project = project()
        let first = try unwrap(project.addClip(picture, at: 0, role: .screen))
        let second = try unwrap(project.addClip(picture, at: 10, role: .screen))
        project.moveClip(id: second.id, by: -20)
        #expect(project.clip(second.id)?.range == TimeRange(start: 4, end: 8))
        project.moveClip(id: first.id, by: -3)
        #expect(project.clip(first.id)?.range.start == 0)
        project.moveClip(id: second.id, by: 100)
        #expect(project.clip(second.id)?.range == TimeRange(start: 56, end: 60))
    }

    @Test func slippingStaysInsideTheMovie() throws {
        var project = project()
        let clip = try unwrap(project.addClip(movie, at: 5, role: .screen))
        project.setClipEnd(id: clip.id, to: 10)
        project.slipClip(id: clip.id, by: 3)
        #expect(abs((project.clip(clip.id)?.offset ?? 0) - 3) < 1e-9)
        project.slipClip(id: clip.id, by: 10)
        #expect(abs((project.clip(clip.id)?.offset ?? 0) - 5) < 1e-9)
        project.slipClip(id: clip.id, by: -20)
        #expect(project.clip(clip.id)?.offset == 0)
        #expect(project.clip(clip.id)?.range == TimeRange(start: 5, end: 10))
    }

    /// ⌥→ moves the content a frame later: by slipping the movie when it
    /// has frames to spare, otherwise by moving the clip (MD-5).
    @Test func nudgesMoveTheContentByAFrame() throws {
        var project = project()
        let clip = try unwrap(project.addClip(movie, at: 5, role: .screen))
        project.setClipEnd(id: clip.id, to: 10)
        let frame = 1.0 / 30
        // At the movie's start: a later nudge moves the clip.
        project.nudgeClip(id: clip.id, frames: 1, frameDuration: frame)
        var nudged = try unwrap(project.clip(clip.id))
        #expect(abs(nudged.range.start - (5 + frame)) < 1e-9 && nudged.offset == 0)
        // An earlier nudge slips the movie: the clip stays put.
        project.nudgeClip(id: clip.id, frames: -2, frameDuration: frame)
        nudged = try unwrap(project.clip(clip.id))
        #expect(abs(nudged.range.start - (5 + frame)) < 1e-9)
        #expect(abs(nudged.offset - 2 * frame) < 1e-9)
        // Either way the movie's frame at a moment moved by exactly the nudge.
        #expect(abs(nudged.mediaTime(atSource: 7) - (7 - 5 + frame)) < 1e-9)
    }

    @Test func splittingKeepsBothPartsPlaying() throws {
        var project = project()
        let clip = try unwrap(project.addClip(movie, at: 5, role: .screen))
        let second = try unwrap(project.splitClip(id: clip.id, at: 8))
        #expect(project.clip(clip.id)?.range == TimeRange(start: 5, end: 8))
        #expect(second.range == TimeRange(start: 8, end: 15))
        #expect(abs(second.offset - 3) < 1e-9)
        let tooShort = project.splitClip(id: second.id, at: 8.1)
        #expect(tooShort == nil)
    }

    @Test func aRoleThatCollidesIsRefused() throws {
        var project = project()
        var main = try unwrap(project.addClip(movie, at: 0, role: .screen))
        _ = try unwrap(project.addClip(movie, at: 5, role: .camera))
        main.role = .camera
        let collided = project.updateClip(main)
        #expect(!collided)
        #expect(project.clip(main.id)?.role == .screen)
        main.role = .fullFrame
        main.crossfade = 3
        let updated = project.updateClip(main)
        #expect(updated)
        #expect(project.clip(main.id)?.crossfade == MediaClip.maximumCrossfade)
    }

    @Test func removingAnItemRemovesItsClips() throws {
        var project = project()
        _ = try unwrap(project.addClip(movie, at: 0, role: .screen))
        _ = try unwrap(project.addClip(picture, at: 20, role: .screen))
        project.removeMedia(id: movie.id)
        #expect(project.clips.count == 1)
        #expect(project.media.map(\.id) == [picture.id])
    }

    // MARK: Sync (MD-5)

    @Test func syncCoversTheMoviesOverlapWithTheRecording() throws {
        var project = project(duration: 30)
        let clip = try unwrap(project.addClip(movie, at: 5, role: .camera))
        var applied = project.applySync(id: clip.id, mediaStart: 22, confidence: 8)
        #expect(applied)
        var synced = try unwrap(project.clip(clip.id))
        #expect(synced.range == TimeRange(start: 22, end: 30))
        #expect(synced.offset == 0 && synced.syncConfidence == 8)
        // Started before the recording: the clip begins at 0, into the movie.
        applied = project.applySync(id: clip.id, mediaStart: -3, rate: 1.001, confidence: 5)
        #expect(applied)
        synced = try unwrap(project.clip(clip.id))
        #expect(synced.range.start == 0)
        #expect(abs(synced.offset - 3 * 1.001) < 1e-9)
        #expect(abs(synced.range.end - (-3 + 10 / 1.001)) < 1e-9)
        #expect(synced.rate == 1.001)
    }

    @Test func syncAvoidsOtherClips() throws {
        var project = project(duration: 30)
        _ = try unwrap(project.addClip(movie, at: 0, role: .camera))
        let clip = try unwrap(project.addClip(movie, at: 20, role: .camera))
        // Lines up at 5–15, but 5–10 is taken: it keeps the free part.
        let applied = project.applySync(id: clip.id, mediaStart: 5, confidence: 9)
        #expect(applied)
        let synced = try unwrap(project.clip(clip.id))
        #expect(synced.range == TimeRange(start: 10, end: 15))
        #expect(abs(synced.offset - 5) < 1e-9)
    }

    // MARK: Over time

    @Test func crossfadesAndPushIn() {
        var clip = MediaClip(mediaID: picture.id, range: TimeRange(start: 5, end: 15), crossfade: 0.5, pushIn: true)
        #expect(clip.opacity(at: 4.9) == 0)
        #expect(clip.opacity(at: 5) == 0)
        let fading = clip.opacity(at: 5.25)
        #expect(fading > 0 && fading < 1)
        #expect(clip.opacity(at: 10) == 1)
        #expect(clip.opacity(at: 15) == 0)
        #expect(clip.pushInScale(at: 5) == 1)
        #expect(abs(clip.pushInScale(at: 15) - MediaClip.pushInScale) < 1e-9)
        clip.pushIn = false
        #expect(clip.pushInScale(at: 15) == 1)
    }

    // MARK: Saving

    @Test func clipsSurviveSavingAndOldProjectsOpen() throws {
        var project = project()
        _ = try unwrap(project.addClip(movie, at: 3, role: .camera))
        #expect(!project.isUnedited)
        let data = try JSONEncoder().encode(project)
        #expect(try JSONDecoder().decode(VideoEditProject.self, from: data) == project)

        var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "media")
        json.removeValue(forKey: "clips")
        let old = try JSONDecoder().decode(VideoEditProject.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.media.isEmpty && old.clips.isEmpty)
    }

    @Test func aShorterRecordingDropsClipsPastItsEnd() throws {
        var project = project()
        let kept = try unwrap(project.addClip(movie, at: 5, role: .screen))
        _ = try unwrap(project.addClip(movie, at: 40, role: .screen))
        project.adapt(toSourceDuration: 12)
        #expect(project.clips.map(\.id) == [kept.id])
        #expect(project.clip(kept.id)?.range == TimeRange(start: 5, end: 12))
    }
}

/// Clips in the composition, the preview and exports (MD-3, MD-6, MD-7).
@Suite("Imported clips in the composition")
struct MediaClipCompositionTests {
    private let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])

    /// A movie item with its file outside the library, and the media to
    /// build with (loaded from that file).
    private func importedMovie(_ url: URL, duration: Double) async throws -> (MediaItem, ClipMedia) {
        let item = MediaItem(kind: .video, fileName: url.lastPathComponent, name: "Clip", duration: duration,
                             size: CGSize(width: 160, height: 90), hasAudio: true)
        let media = await ClipMedia.load(movies: [item.id: url])
        #expect(media.movies[item.id] != nil)
        return (item, media)
    }

    private func frame(_ edit: EditComposition, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: edit.composition)
        generator.videoComposition = edit.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    private func rgb(of image: CGImage) -> (Int, Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let width = image.width, height = image.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes { raw in
            let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        // Top-left origin.
        return { x, y in
            let i = (y * width + x) * 4
            return (data[i], data[i + 1], data[i + 2])
        }
    }

    private func pixels(_ image: CIImage, size: CGSize) -> (Int, Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let width = Int(size.width), height = Int(size.height)
        var data = [UInt8](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &data, rowBytes: width * 4, bounds: CGRect(origin: .zero, size: size),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        // Bottom-left origin (Core Image).
        return { x, y in
            let i = ((height - 1 - y) * width + x) * 4
            return (data[i], data[i + 1], data[i + 2])
        }
    }

    /// Movies whose colors are checked are tagged Rec. 709, like the
    /// recorder's files: untagged video is read differently from one Mac to
    /// another, which turned pure green yellowish on CI.
    @Test func aScreenClipShowsInPlaceOfTheRecording() async throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try await TestMovie.make(TestMovie.Spec(duration: 2, color: (0, 0, 255), tagsRec709: true), in: directory)
        let clipURL = try await TestMovie.make(TestMovie.Spec(duration: 1, color: (0, 255, 0), tagsRec709: true), in: directory)
        let source = try await SourceMedia.load(url: recording)
        let (item, clipMedia) = try await importedMovie(clipURL, duration: 1)

        var project = VideoEditProject.initial(for: source)
        project.addMedia(item)
        let clip = try unwrap(project.addClip(item, at: 0.5, role: .screen))
        #expect(clip.range == TimeRange(start: 0.5, end: 1.5))
        let edit = try CompositionBuilder.build(source: source, tracks: try await source.loadTracks(), project: project,
                                                options: .init(frameRate: 30), clipMedia: clipMedia)
        #expect(edit.clipTrackIDs[.main] != nil)
        #expect(edit.videoComposition?.customVideoCompositorClass != nil)

        let before = rgb(of: try await frame(edit, at: 0.25))(80, 45)
        #expect(before.r > 200 && before.g < 60, "before the clip: \(before)")
        let during = rgb(of: try await frame(edit, at: 1))(80, 45)
        #expect(during.g > 200 && during.r < 60, "during the clip: \(during)")
        let after = rgb(of: try await frame(edit, at: 1.75))(80, 45)
        #expect(after.r > 200 && after.g < 60, "after the clip: \(after)")
    }

    /// A recording made without a webcam uses an imported camera (MD-4).
    @Test func aCameraClipWorksWithoutAWebcam() async throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try await TestMovie.make(TestMovie.Spec(duration: 2, color: (0, 0, 255), tagsRec709: true), in: directory)
        let clipURL = try await TestMovie.make(TestMovie.Spec(duration: 2, color: (255, 0, 0), tagsRec709: true), in: directory)
        let source = try await SourceMedia.load(url: recording)
        #expect(source.camera == nil)
        let (item, clipMedia) = try await importedMovie(clipURL, duration: 2)

        var project = VideoEditProject.initial(for: source)
        project.addMedia(item)
        _ = try unwrap(project.addClip(item, at: 0, role: .camera))
        let edit = try CompositionBuilder.build(source: source, tracks: try await source.loadTracks(), project: project,
                                                options: .init(frameRate: 30), clipMedia: clipMedia)
        #expect(edit.cameraTrackID == nil)
        #expect(edit.clipTrackIDs[.camera] != nil)
        let rect = try #require(edit.plan.cameraRect) // bottom-left origin
        let image = try await frame(edit, at: 1)
        let center = rgb(of: image)(Int(rect.midX), image.height - Int(rect.midY))
        #expect(center.b > 200 && center.r < 60)
        // Outside the camera, the screen.
        #expect(rgb(of: image)(150, 10).r > 200)
    }

    /// Speed changes and cuts apply to clips as to the screen, so a synced
    /// clip stays in sync (ADR-50).
    @Test func clipsFollowSpeedChanges() async throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try await TestMovie.make(TestMovie.Spec(duration: 4), in: directory)
        let clipURL = try await TestMovie.make(TestMovie.Spec(duration: 2), in: directory)
        let source = try await SourceMedia.load(url: recording)
        let (item, clipMedia) = try await importedMovie(clipURL, duration: 2)

        var project = VideoEditProject.initial(for: source)
        project.speedSegments = [SpeedSegment(range: TimeRange(start: 0, end: 2), rate: 2)]
        project.addMedia(item)
        _ = try unwrap(project.addClip(item, at: 1, role: .fullFrame))
        let edit = try CompositionBuilder.build(source: source, tracks: try await source.loadTracks(), project: project,
                                                options: .init(frameRate: 30), clipMedia: clipMedia)
        let laneID = try #require(edit.clipTrackIDs[.main])
        let lane = try #require(edit.composition.track(withTrackID: laneID))
        let shown = lane.segments.filter { !$0.isEmpty }.map(\.timeMapping.target)
        // Source 1–2 at double speed is output 0.5–1; source 2–3 is output 1–2.
        let start = try #require(shown.first).start.seconds
        let end = try #require(shown.last).end.seconds
        #expect(abs(start - 0.5) < 0.01)
        #expect(abs(end - 2) < 0.01)
    }

    @Test func clipSoundSilencesTheMicrophone() async throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try await TestMovie.make(TestMovie.Spec(duration: 3, audioAmplitudes: [0, 0.5]), in: directory)
        let clipURL = try await TestMovie.make(TestMovie.Spec(duration: 1, audioAmplitudes: [0.5]), in: directory)
        let source = try await SourceMedia.load(url: recording)
        let (item, clipMedia) = try await importedMovie(clipURL, duration: 1)

        var project = VideoEditProject.initial(for: source)
        project.addMedia(item)
        var clip = try unwrap(project.addClip(item, at: 1, role: .camera))
        clip.sound = .replacesMicrophone
        let updated = project.updateClip(clip)
        #expect(updated)
        let edit = try CompositionBuilder.build(source: source, tracks: try await source.loadTracks(), project: project,
                                                options: .init(frameRate: 30), clipMedia: clipMedia)
        #expect(edit.audioInputs.contains { $0.kind == .clip })
        #expect(edit.microphoneSilences.count == 1)
        let silence = try #require(edit.microphoneSilences.first)
        #expect(abs(silence.start - 1) < 1e-6 && abs(silence.end - 2) < 1e-6)
        #expect(edit.hasAudibleAudio)
    }

    /// A clip set to replace the microphone but with no sound of its own
    /// leaves the microphone on, rather than leaving the video silent.
    @Test func aClipWithoutSoundKeepsTheMicrophone() async throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try await TestMovie.make(TestMovie.Spec(duration: 3, audioAmplitudes: [0, 0.5]), in: directory)
        let clipURL = try await TestMovie.make(TestMovie.Spec(duration: 1, audioAmplitudes: []), in: directory)
        let source = try await SourceMedia.load(url: recording)
        let (item, clipMedia) = try await importedMovie(clipURL, duration: 1)

        var project = VideoEditProject.initial(for: source)
        project.addMedia(item)
        var clip = try unwrap(project.addClip(item, at: 1, role: .camera))
        clip.sound = .replacesMicrophone
        let updated = project.updateClip(clip)
        #expect(updated)
        let edit = try CompositionBuilder.build(source: source, tracks: try await source.loadTracks(), project: project,
                                                options: .init(frameRate: 30), clipMedia: clipMedia)
        #expect(edit.microphoneSilences.isEmpty)
    }

    /// A movie that can't be read counts as loaded, so each edit doesn't
    /// try to load it again.
    @Test func anUnreadableMovieIsNotLoadedAgain() async throws {
        let item = MediaItem(kind: .video, fileName: "gone.mov", name: "Gone", duration: 2, size: CGSize(width: 160, height: 90))
        var project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/x.mp4"), sourceDuration: 10)
        project.media = [item]
        let missing = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).mov")
        let media = await ClipMedia.load(movies: [item.id: missing])
        #expect(media.movies.isEmpty)
        #expect(media.matches(project))
        project.media = []
        #expect(!media.matches(project))
    }

    @Test func theMicrophoneFadesAroundASilence() throws {
        let envelope = CompositionBuilder.volumeEnvelope(joins: [], silences: [TimeRange(start: 2, end: 3)])
        func gain(_ time: Double) -> Double? { envelope.first { abs($0.time - time) < 1e-9 }?.gain }
        #expect(gain(0) == 1)
        #expect(gain(2 - CompositionBuilder.silenceFade) == 1)
        #expect(gain(2) == 0 && gain(3) == 0)
        #expect(gain(3 + CompositionBuilder.silenceFade) == 1)

        let composition = AVMutableComposition()
        let track = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let parameters = CompositionBuilder.mixParameters(for: track, volume: 0.8, joins: [5], silences: [TimeRange(start: 2, end: 3)])
        var start: Float = 0, end: Float = 0
        var range = CMTimeRange()
        #expect(parameters.getVolumeRamp(for: CMTime(seconds: 1.98, preferredTimescale: 60_000), startVolume: &start, endVolume: &end, timeRange: &range))
        #expect(start == 0.8 && end == 0)
        #expect(parameters.getVolumeRamp(for: CMTime(seconds: 3.02, preferredTimescale: 60_000), startVolume: &start, endVolume: &end, timeRange: &range))
        #expect(start == 0 && end == 0.8)
    }

    /// Sync by Sound reads a clip's sound at 16 kHz mono (ADR-51).
    @Test func clipSoundDecodesForSync() async throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await TestMovie.make(TestMovie.Spec(duration: 2, audioAmplitudes: [0.5]), in: directory)
        let audio = try await SoundSync.decodeClip(url)
        #expect(abs(audio.duration - 2) < 0.1)
        #expect(audio.samples.contains { abs($0) > 0.1 })

        let silent = try await TestMovie.make(TestMovie.Spec(duration: 1, audioAmplitudes: []), in: directory)
        await #expect(throws: SoundSync.Failure.self) { try await SoundSync.decodeClip(silent) }
    }

    // MARK: Drawing

    private func plan(_ clips: [MediaClip], items: [MediaItem], padding: Double = 0) -> RenderPlan {
        var project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/x.mp4"), sourceDuration: 10)
        project.background.padding = padding
        project.media = items
        project.clips = clips
        return RenderPlan(project: project, sourceSize: CGSize(width: 160, height: 90))
    }

    private func solid(_ color: CIColor, _ size: CGSize) -> CIImage {
        CIImage(color: color).cropped(to: CGRect(origin: .zero, size: size))
    }

    @Test func aFullFramePictureFitsWithBars() throws {
        let item = MediaItem(kind: .picture, fileName: "square.png", name: "Square", duration: 0, size: CGSize(width: 90, height: 90))
        let clip = MediaClip(mediaID: item.id, range: TimeRange(start: 0, end: 4), role: .fullFrame, fit: .fit)
        let plan = plan([clip], items: [item])
        #expect(plan.needsCustomCompositor)
        let renderer = FrameRenderer(plan: plan)
        let renderClip = try #require(plan.activeClips(at: 2).first)
        #expect(renderClip.pictureURL != nil)
        let image = renderer.render(source: solid(CIColor(red: 0, green: 0, blue: 1), plan.sourceSize), outputTime: 2,
                                    clips: [ClipFrame(clip: renderClip, image: solid(CIColor(red: 0, green: 1, blue: 0), item.size))])
        let pixel = pixels(image, size: plan.renderSize)
        let center = pixel(80, 45)
        #expect(center.g > 200 && center.b < 60)
        // A square in a wide frame: black bars at the sides, not the screen.
        let side = pixel(5, 45)
        #expect(side.r < 20 && side.g < 20 && side.b < 20)
    }

    @Test func screenClipsCrossfadeWithTheRecording() throws {
        let item = MediaItem(kind: .picture, fileName: "slide.png", name: "Slide", duration: 0, size: CGSize(width: 160, height: 90))
        let clip = MediaClip(mediaID: item.id, range: TimeRange(start: 2, end: 6), role: .screen, fit: .fill, crossfade: 1)
        let plan = plan([clip], items: [item])
        let renderer = FrameRenderer(plan: plan)
        let renderClip = try #require(plan.activeClips(at: 2.5).first)
        func color(at time: Double) -> (r: UInt8, g: UInt8, b: UInt8) {
            let image = renderer.render(source: solid(CIColor(red: 1, green: 0, blue: 0), plan.sourceSize), outputTime: time,
                                        clips: [ClipFrame(clip: renderClip, image: solid(CIColor(red: 0, green: 0, blue: 1), item.size))])
            return pixels(image, size: plan.renderSize)(80, 45)
        }
        let halfway = color(at: 2.5)
        #expect(halfway.r > 40 && halfway.b > 40)
        let full = color(at: 4)
        #expect(full.b > 200 && full.r < 30)
    }

    /// A camera clip dissolving over the webcam is framed as it is once the
    /// dissolve ends: no jump when a portrait clip meets a wide webcam.
    @Test func cameraClipsKeepTheirFramingThroughTheDissolve() throws {
        let item = MediaItem(kind: .picture, fileName: "phone.png", name: "Phone", duration: 0, size: CGSize(width: 90, height: 160))
        let clip = MediaClip(mediaID: item.id, range: TimeRange(start: 0, end: 6), role: .camera, fit: .fill, crossfade: 1)
        var project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/x.mp4"), sourceDuration: 10)
        project.background.padding = 0
        project.camera = CameraOverlay(center: CGPoint(x: 0.5, y: 0.5), size: 0.8, shape: .square, isMirrored: false)
        project.media = [item]
        project.clips = [clip]
        let plan = RenderPlan(project: project, sourceSize: CGSize(width: 320, height: 180))
        let rect = try #require(plan.cameraRect)
        let renderer = FrameRenderer(plan: plan)
        let renderClip = try #require(plan.activeClips(at: 0.5).first)
        // A portrait picture: red, with a green band across its middle quarter.
        let band = solid(CIColor(red: 0, green: 1, blue: 0), CGSize(width: 90, height: 40))
            .transformed(by: CGAffineTransform(translationX: 0, y: 60))
        let picture = band.composited(over: solid(CIColor(red: 1, green: 0, blue: 0), item.size))
        let webcam = solid(CIColor(red: 0, green: 0, blue: 0), CGSize(width: 160, height: 90))
        func green(at time: Double, height fraction: CGFloat) throws -> Int {
            let layer = try #require(renderer.cameraLayer(webcam, clip: ClipFrame(clip: renderClip, image: picture), at: time))
            return Int(pixels(layer, size: plan.renderSize)(Int(rect.midX), Int(rect.minY + rect.height * fraction)).g)
        }
        // The band fills the middle of the square, red above and below it.
        #expect(try green(at: 3, height: 0.5) > 200)
        #expect(try green(at: 3, height: 0.2) < 40)
        for fraction in [0.2, 0.5, 0.8] as [CGFloat] {
            // 0.75 s into a 1 s dissolve: 94 % clip, still blended.
            let blended = try green(at: 0.75, height: fraction)
            let full = try green(at: 3, height: fraction)
            #expect(abs(blended - full) < 30, "at \(fraction) of the height")
        }
    }

    // MARK: Importing

    /// Animated GIFs become movies that keep their timing (ADR-50).
    @Test func animatedGIFsBecomeMovies() async throws {
        // Hosted VMs may have no HEVC-with-alpha encoder.
        guard AVOutputSettingsAssistant.availableOutputSettingsPresets().contains(.hevc1920x1080WithAlpha) else { return }
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gif = directory.appendingPathComponent("spinner.gif")
        let destination = try #require(CGImageDestinationCreateWithURL(gif as CFURL, UTType.gif.identifier as CFString, 3, nil))
        for color: CGFloat in [0, 0.5, 1] {
            let context = try #require(CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red: color, green: 0, blue: 1 - color, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
            let frame = try #require(context.makeImage())
            CGImageDestinationAddImage(destination, frame, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2],
            ] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))

        let source = try #require(CGImageSourceCreateWithURL(gif as CFURL, nil))
        let movie = directory.appendingPathComponent("spinner.mov")
        try await GIFMovieWriter.write(source, to: movie)
        let item = try await MediaLibrary.describeMovie(movie, id: UUID(), name: "spinner.gif")
        #expect(abs(item.duration - 0.6) < 0.02)
        #expect(item.size == GIFMovieWriter.outputSize(CGSize(width: 40, height: 30)))
        #expect(Int(item.size.width) % 2 == 0 && Int(item.size.height) % 2 == 0)
        #expect(min(item.size.width, item.size.height) >= GIFMovieWriter.minimumShortSide - 2)
    }
}
