import AppCore
import AVFoundation
import Foundation
import Synchronization
import Sharing
import Testing
import Transcription
@testable import VideoEditor

@Suite("Shared video versions")
struct HLSLadderTests {
    @Test func versionsFollowTheCanvas() {
        let hd = HLSLadder.rungs(canvas: CGSize(width: 1920, height: 1080), frameRate: 60)
        #expect(hd.map(\.name) == ["1080p", "720p", "480p"])
        #expect(hd.map(\.frameRate) == [60, 30, 30])
        #expect(hd[0].width == 1920 && hd[0].averageBitrate == 3_700_000 && hd[0].peakBitrate == 7_400_000)
        #expect(hd[2].width == 854 && hd[2].height == 480)

        // A 16:10 display: versions keep its shape; bitrates follow the pixels.
        let retina = HLSLadder.rungs(canvas: CGSize(width: 3456, height: 2160), frameRate: 30)
        #expect(retina.map(\.name) == ["2160p", "1440p", "1080p", "720p", "480p"])
        #expect(retina[2].width == 1728 && retina[2].height == 1080)
        #expect(retina[2].averageBitrate == 2_520_000)

        // Portrait phone footage: the shorter side is the width.
        let portrait = HLSLadder.rungs(canvas: CGSize(width: 1080, height: 1920), frameRate: 30)
        #expect(portrait.first?.width == 1080 && portrait.first?.height == 1920)

        #expect(HLSLadder.rungs(canvas: CGSize(width: 2560, height: 1440), frameRate: 30, highest: 1080).first?.name == "1080p")
        let tiny = HLSLadder.rungs(canvas: CGSize(width: 640, height: 360), frameRate: 30)
        #expect(tiny.map(\.name) == ["360p"])
    }

    @Test func playlistsListEverySegment() {
        let text = HLSLadder.mediaPlaylist(segmentDurations: [6, 6, 1.5])
        #expect(text.hasPrefix("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:6\n"))
        #expect(text.contains("#EXT-X-MAP:URI=\"init.mp4\""))
        #expect(text.contains("#EXTINF:1.500,\n00003.m4s\n"))
        #expect(text.hasSuffix("#EXT-X-ENDLIST\n"))
    }

    /// Two versions of a 13 s movie: 6 s segments in both, keyframes lined
    /// up, sound in each, and the segments play back as one movie.
    @Test func encodesSegmentedVersions() async throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await TestMovie.make(.init(duration: 13, width: 640, height: 360, audioAmplitudes: [0.5]), in: directory)
        let source = try await SourceMedia.load(url: url)
        let project = VideoEditProject(sourceURL: url, sourceDuration: source.duration)
        let edit = try await CompositionBuilder.build(source: source, project: project, options: .init(shortSide: 360, frameRate: 30))
        let rungs = [
            HLSRung(name: "360p", width: 640, height: 360, frameRate: 30, averageBitrate: 600_000, peakBitrate: 1_200_000),
            HLSRung(name: "180p", width: 320, height: 180, frameRate: 15, averageBitrate: 200_000, peakBitrate: 400_000),
        ]
        let output = directory.appendingPathComponent("share", isDirectory: true)
        let files = Mutex<[String]>([])
        let renditions = try await HLSLadderEncoder(edit: edit, rungs: rungs, directory: output,
                                                    onFile: { file in files.withLock { $0.append(file.path) } }).run()

        #expect(renditions.map(\.name) == ["360p", "180p"])
        for rendition in renditions {
            #expect(rendition.segmentDurations.count == 3)
            #expect(abs(rendition.segmentDurations.reduce(0, +) - 13) < 0.2)
            #expect(abs(rendition.segmentDurations[0] - 6) < 0.1)
            #expect(rendition.codecs.hasPrefix("avc1.64"))
            #expect(rendition.codecs.hasSuffix(",mp4a.40.2"))
            #expect(rendition.bandwidth > 0 && rendition.averageBandwidth > 0)

            let folder = output.appendingPathComponent(rendition.name)
            let playlist = try String(contentsOf: folder.appendingPathComponent("index.m3u8"), encoding: .utf8)
            #expect(playlist.contains("00003.m4s"))

            // init.mp4 + the segments make one fragmented movie.
            var joined = try Data(contentsOf: folder.appendingPathComponent("init.mp4"))
            for index in 1...3 { joined += try Data(contentsOf: folder.appendingPathComponent(HLSLadder.segmentName(index))) }
            let movie = directory.appendingPathComponent("\(rendition.name).mp4")
            try joined.write(to: movie)
            let asset = AVURLAsset(url: movie)
            #expect(abs(try await asset.load(.duration).seconds - 13) < 0.2)
            let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
            #expect(try await video.load(.naturalSize) == CGSize(width: rendition.width, height: rendition.height))
            #expect(abs(try await video.load(.nominalFrameRate) - Float(rendition.frameRate)) < 1)
            #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
        }

        if let folder = ProcessInfo.processInfo.environment["PK_SNAPSHOT_DIR"] {
            let copy = URL(fileURLWithPath: folder).appendingPathComponent("share")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: output, to: copy)
        }
        let written = Set(files.withLock { $0 })
        #expect(written.isSuperset(of: ["360p/init.mp4", "360p/00001.m4s", "360p/index.m3u8", "180p/00003.m4s"]))
        #expect(written.contains("previews/sprite-1.jpg") && written.contains("previews/thumbnails.vtt"))
        let thumbnails = try String(contentsOf: output.appendingPathComponent("previews/thumbnails.vtt"), encoding: .utf8)
        // 13 s every 5 s: frames at 0, 5 and 10.
        #expect(thumbnails.contains("00:00:10.000 --> 00:00:13.000\nsprite-1.jpg#xywh=320,0,160,90"))
    }

    /// Everything a shared version holds, listed with sizes and hashes.
    @Test func packagesHoldEveryFile() async throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try await TestMovie.make(.init(duration: 8, width: 640, height: 360, audioAmplitudes: [0.5]), in: directory)
        let source = try await SourceMedia.load(url: url)
        var project = VideoEditProject(sourceURL: url, sourceDuration: source.duration)
        project.chapters = [Chapter(start: 0, title: "Intro"), Chapter(start: 4, title: "Main")]
        let words = ["Hello", "there.", "This", "is", "the", "main", "part."].enumerated().map { index, text in
            TranscriptWord(text: text, start: 0.5 + Double(index) * 0.9, end: 0.5 + Double(index) * 0.9 + 0.6)
        }
        project.transcript = Transcript(language: .english, localeIdentifier: "en-US", engine: "test", words: words)
        let cut = project.addCut(TimeRange(start: 0.05, end: 0.45))
        #expect(cut)

        let folder = directory.appendingPathComponent("package", isDirectory: true)
        let package = try await SharePackageBuilder.build(
            source: source, project: project, zoomPaths: [:], cover: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            options: SharePackageOptions(highest: 2160, includesDownload: true), into: folder
        )
        let manifest = package.manifest
        #expect(package.primaryRendition == "360p")
        #expect(manifest.renditions.map(\.name) == ["360p"])
        #expect(manifest.renditions.first?.playlist == "360p/index.m3u8" && manifest.renditions.first?.segments == 2)
        #expect(manifest.captions == [ShareManifest.Caption(language: "en", label: "English", path: "captions/en.vtt")])
        #expect(manifest.chapters.map(\.title) == ["Intro", "Main"])
        // The cut moves "Main" 0.4 s earlier.
        #expect(abs((manifest.chapters.last?.start ?? 0) - 3.6) < 0.05)
        let paths = Set(manifest.files.map(\.path))
        #expect(paths.isSuperset(of: ["cover.jpg", "chapters.vtt", "chapters.json", "transcript.json", "captions/en.vtt",
                                      "360p/init.mp4", "360p/00001.m4s", "360p/00002.m4s", "360p/index.m3u8",
                                      "previews/sprite-1.jpg", "previews/thumbnails.vtt", "download.mp4"]))
        #expect(manifest.files.allSatisfy { $0.size > 0 && $0.sha256.count == 64 })

        let transcript = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("transcript.json"))) as? [String: Any]
        let sentences = try #require(transcript?["sentences"] as? [[String: Any]])
        #expect(sentences.map { $0["text"] as? String } == ["Hello there.", "This is the main part."])
    }

    /// The version uploaded first: the largest up to 1080p.
    @Test func primaryVersionIsTheLargestUpTo1080p() {
        #expect(SharePackageBuilder.primaryRendition(["2160p", "1440p", "1080p", "720p"]) == "1080p")
        #expect(SharePackageBuilder.primaryRendition(["720p", "480p"]) == "720p")
        #expect(SharePackageBuilder.primaryRendition(["1440p"]) == "1440p")
    }

    /// Scrub previews are written a sheet at a time as frames come in, not
    /// all at the end, and the index points each moment at its sheet.
    @Test func previewSheetsAreWrittenAsTheyFill() throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var options = PreviewOptions()
        options.width = 16
        options.columns = 2
        options.rows = 1
        let files = Mutex<[String]>([])
        let writer = PreviewSheetWriter(options: options, folder: directory.appendingPathComponent("previews"), duration: 12,
                                        onFile: { file in files.withLock { $0.append(file.path) } })
        func frame() throws -> CGImage {
            let context = try #require(CGContext(data: nil, width: 16, height: 9, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue))
            return try #require(context.makeImage())
        }

        try writer.add(frame())
        #expect(files.withLock { $0 }.isEmpty)
        try writer.add(frame())
        // The first sheet is out as soon as it's full.
        #expect(files.withLock { $0 } == ["previews/sprite-1.jpg"])
        try writer.add(frame())
        try writer.finish()
        #expect(files.withLock { $0 } == ["previews/sprite-1.jpg", "previews/sprite-2.jpg", "previews/thumbnails.vtt"])

        let vtt = try String(contentsOf: directory.appendingPathComponent("previews/thumbnails.vtt"), encoding: .utf8)
        #expect(vtt.contains("00:00:05.000 --> 00:00:10.000\nsprite-1.jpg#xywh=16,0,16,9"))
        #expect(vtt.contains("00:00:10.000 --> 00:00:12.000\nsprite-2.jpg#xywh=0,0,16,9"))
    }

    @Test func noPreviewFramesWriteNothing() throws {
        let directory = try TestMovie.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = Mutex<[String]>([])
        let writer = PreviewSheetWriter(options: PreviewOptions(), folder: directory.appendingPathComponent("previews"), duration: 1,
                                        onFile: { file in files.withLock { $0.append(file.path) } })
        try writer.finish()
        #expect(files.withLock { $0 }.isEmpty)
    }
}
