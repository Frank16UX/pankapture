import AgentTools
import AppCore
import AutoEdit
import AVFoundation
import Foundation
import Testing
import Transcription
@testable import VideoEditor

/// Chapters, title and summary (PRD CH-1–CH-3, AG-4; ADR-53).
@Suite("Chapters")
struct ChapterTests {
    private func input(_ starts: [Double], breaks: Set<Int> = [], duration: Double) -> ChapterPass.Input {
        ChapterPass.Input(
            sentences: starts.enumerated().map { ChapterPass.Sentence(start: $1, text: "Sentence \($0).", followsSectionBreak: breaks.contains($0)) },
            duration: duration, language: .english
        )
    }

    private func answer(_ chapters: [(Int, String)], title: String = "A tour of the app") -> String {
        let items = chapters.map { "{\"sentence\": \($0.0), \"title\": \"\($0.1)\", \"description\": \"What happens.\"}" }
        return "{\"title\": \"\(title)\", \"summary\": \"It shows the app.\", \"chapters\": [\(items.joined(separator: ","))]}"
    }

    @Test func answersAreCheckedAndFixed() throws {
        let input = input([0, 10, 25, 50, 60, 95], duration: 120)
        let proposal = try ChapterPass.interpret(answer([(1, " Intro "), (3, "Setup"), (4, "Too close"), (5, "Wrap up")]), input: input)
        // The first chapter moves to the start; one 10 s after another goes.
        #expect(proposal.chapters.map(\.sentence) == [0, 3, 5])
        #expect(proposal.chapters.map(\.title) == ["Intro", "Setup", "Wrap up"])
        #expect(proposal.warnings.count == 2)
        #expect(proposal.title == "A tour of the app")
        #expect(proposal.summary == "It shows the app.")
    }

    @Test func badAnswersFail() {
        let input = input([0, 20, 40, 60], duration: 60)
        #expect(throws: ChapterPass.Failure.self) { try ChapterPass.interpret("not json", input: input) }
        #expect(throws: ChapterPass.Failure.self) { try ChapterPass.interpret(answer([(0, "A"), (9, "B")]), input: input) }
        #expect(throws: ChapterPass.Failure.self) { try ChapterPass.interpret(answer([(0, "A"), (1, " ")]), input: input) }
        #expect(throws: ChapterPass.Failure.self) { try ChapterPass.interpret(answer([(0, "A")], title: ""), input: input) }
        // A minute holds three chapters at most.
        #expect(throws: ChapterPass.Failure.self) {
            try ChapterPass.interpret(answer([(0, "A"), (1, "B"), (2, "C"), (3, "D")]), input: input)
        }
    }

    @Test func rulesStartChaptersAtSectionBreaks() {
        let proposal = ChapterPass.rules(input([0, 12, 30, 40, 70], breaks: [2, 3, 4], duration: 90))
        // Section breaks at 30 and 70 s; the one at 40 s is too close to 30 s.
        #expect(proposal.chapters.map(\.sentence) == [0, 2, 4])
        #expect(proposal.chapters.allSatisfy { $0.title.isEmpty })
        #expect(proposal.title.isEmpty)

        let none = ChapterPass.rules(input([0, 12, 30], duration: 60))
        #expect(none.chapters.isEmpty)
        #expect(!none.warnings.isEmpty)
    }

    @Test func chapterCountsFollowLength() {
        #expect(ChapterPass.countRange(duration: 30) == 1...1)
        #expect(ChapterPass.countRange(duration: 120) == 3...6)
        #expect(ChapterPass.countRange(duration: 3600) == 3...12)
        #expect(ChapterPass.clipped("Setting up the whole development environment from scratch", to: 30) == "Setting up the whole…")
    }

    @Test func chaptersFollowCuts() {
        var project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/x.mov"), sourceDuration: 100)
        project.chapters = [
            Chapter(start: 2, title: "A"), Chapter(start: 30, title: "B"), Chapter(start: 40, title: "C"), Chapter(start: 80),
        ]
        project.cuts = [TimeRange(start: 25, end: 45)]
        let placed = project.placedChapters()
        // B and C both resume at 25 s; C's start survived, so C stays.
        #expect(placed.map(\.title) == ["A", "C", "Chapter 3"])
        #expect(placed.map(\.start) == [0, 25, 60])
        #expect(placed.map(\.end) == [25, 60, 80])
        #expect(placed.map(\.hasTitle) == [true, true, false])

        let vtt = ChapterFiles.webVTT(placed)
        #expect(vtt.hasPrefix("WEBVTT\n\n1\n00:00:00.000 --> 00:00:25.000\nA\n"))
        #expect(vtt.contains("3\n00:01:00.000 --> 00:01:20.000\nChapter 3\n"))
    }

    @Test func oldProjectsOpenWithoutChapters() throws {
        let project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/x.mov"), sourceDuration: 10)
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(project)) as? [String: Any])
        json["chapters"] = nil
        json["metadata"] = nil
        let decoded = try JSONDecoder().decode(VideoEditProject.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.chapters.isEmpty)
        #expect(decoded.metadata == nil)
    }
}

@MainActor
@Suite("Chapters in the editor", .timeLimit(.minutes(2)))
struct ChapterEditorTests {
    private func editor(duration: Double) async throws -> (VideoEditorModel, URL) {
        let directory = try TestMovie.temporaryDirectory()
        let movie = try await TestMovie.make(TestMovie.Spec(duration: duration, fps: 5, audioAmplitudes: [0.2]), in: directory)
        let model = VideoEditorModel(url: movie, store: ProjectStore(directory: directory.appendingPathComponent("Edits")))
        await model.load()
        #expect(model.media != nil)
        // Never ask a provider from tests.
        model.judgeOverride = .rules
        return (model, directory)
    }

    private func call(_ model: VideoEditorModel, _ name: String, _ arguments: JSONValue = [:]) async throws -> AgentToolResult {
        let tool = try #require(AgentToolCatalog.tool(named: name))
        let checked = try AgentArguments.checked(arguments.setting("id", to: "test"), for: tool)
        return await model.runAgentCall(tool, checked, progress: { _ in })
    }

    private static func words(_ sentences: [(Double, String)]) -> [TranscriptWord] {
        sentences.flatMap { start, text in
            text.split(separator: " ").enumerated().map { index, word in
                TranscriptWord(text: String(word), start: start + Double(index) * 0.4, end: start + Double(index) * 0.4 + 0.3)
            }
        }
    }

    @Test func exportedMP4sCarryTheChapters() async throws {
        let (model, directory) = try await editor(duration: 10)
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = model.project
        project.chapters = [Chapter(start: 0, title: "Intro"), Chapter(start: 5, title: "The main part")]
        let url = directory.appendingPathComponent("chapters.mp4")
        let media = try #require(model.media)
        _ = try await VideoExporter.exportMP4(source: media, project: project, settings: ExportSettings(resolution: .original), to: url)

        let asset = AVURLAsset(url: url)
        let locales = try await asset.load(.availableChapterLocales)
        let groups = try await asset.loadChapterMetadataGroups(withTitleLocale: locales.first ?? Locale(identifier: "en"),
                                                               containingItemsWithCommonKeys: [])
        var titles: [String] = []
        for group in groups {
            let item = group.items.first { $0.commonKey == .commonKeyTitle }
            titles.append(try await item?.load(.stringValue) ?? "")
        }
        #expect(titles == ["Intro", "The main part"])
        #expect(groups.map { $0.timeRange.start.seconds.rounded() } == [0, 5])

        VideoEditorModel.writeChaptersFile(for: project, nextTo: url)
        let vtt = try String(contentsOf: directory.appendingPathComponent("chapters.chapters.vtt"), encoding: .utf8)
        #expect(vtt.contains("The main part"))
    }

    @Test func agentsGenerateAndSetChapters() async throws {
        let (model, directory) = try await editor(duration: 60)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = Transcript(language: .english, localeIdentifier: "en-US", engine: "test", words: Self.words([
            (0.5, "Welcome to the tour."), (3, "Here is the menu."),
            (25, "Now the settings pane."), (28, "It has options."),
            (45, "Finally we export."), (47, "Thanks."),
        ]))
        model.edit { $0.transcript = transcript }

        // No provider: section breaks (long pauses after a sentence) start untitled chapters.
        let generated = try await call(model, "generate_chapters")
        #expect(!generated.isError, "\(generated.summary)")
        #expect(model.undoActionName == "Agent: Generate Chapters")
        let placed = model.placedChapters
        #expect(placed.count == 3)
        #expect(placed.map(\.hasTitle) == [false, false, false])
        // Each starts just before its first word, not before the last one's end.
        #expect(placed.map { ($0.start * 10).rounded() / 10 } == [0, 24.8, 44.8])
        #expect(model.project.metadata?.suggestedBy == "Built-in rules")

        // An agent names them; times are edited seconds.
        _ = try await call(model, "cut", ["ranges": [["start": 10, "end": 20]]])
        let set = try await call(model, "set_chapters", ["chapters": [
            ["start": 0, "title": "Welcome"], ["start": 15, "title": "Settings", "description": "The options."],
        ]])
        #expect(!set.isError, "\(set.summary)")
        #expect(model.placedChapters.map(\.title) == ["Welcome", "Settings"])
        #expect(abs((model.project.chapters.last?.start ?? 0) - 25) < 0.01)
        let state = try await call(model, "get_project")
        #expect(state.structured?["chapters"]?.arrayValue?.count == 2)

        let tooClose = try await call(model, "set_chapters", ["chapters": [["start": 0, "title": "A"], ["start": 0.5, "title": "B"]]])
        #expect(tooClose.isError)
        #expect(model.placedChapters.map(\.title) == ["Welcome", "Settings"])

        let metadata = try await call(model, "set_metadata", ["title": "Settings tour", "summary": "Where the options live."])
        #expect(!metadata.isError)
        #expect(model.project.metadata?.title == "Settings tour")
        #expect(model.undoActionName == "Agent: Set Title and Summary")
    }

    @Test func theCoverIsTheTemplateOverAFrame() async throws {
        let (model, directory) = try await editor(duration: 10)
        defer { try? FileManager.default.removeItem(at: directory) }
        model.edit { $0.chapters = [Chapter(start: 0, title: "Intro"), Chapter(start: 6, title: "Main")] }
        // Suggested: a third into the first chapter.
        #expect(abs(model.coverTime - 2) < 0.01)

        let set = try await call(model, "set_cover", ["time": 4, "title": "A short tour of the settings window and everything in it, in detail"])
        #expect(!set.isError, "\(set.summary)")
        #expect(model.undoActionName == "Agent: Set Cover")
        #expect(abs(model.coverTime - 4) < 0.01)
        #expect(set.images.first?.mimeType == "image/jpeg")

        let cover = try await model.coverImage()
        #expect(cover.width == 1920 && cover.height == 1080)
        let jpeg = try #require(CoverRenderer.jpeg(cover))
        if let folder = ProcessInfo.processInfo.environment["PK_SNAPSHOT_DIR"] {
            try jpeg.write(to: URL(fileURLWithPath: folder).appendingPathComponent("cover.jpg"))
        }
        #expect(CoverRenderer.wrapped(model.project.metadata?.title ?? "", size: 84, width: 1696, maxLines: 2).count <= 2)
        model.useSuggestedCover()
        #expect(!model.isCoverTimeChosen)
    }

    @Test func addingAtThePlayheadAlsoStartsAChapterAtZero() async throws {
        let (model, directory) = try await editor(duration: 10)
        defer { try? FileManager.default.removeItem(at: directory) }
        model.seek(toSource: 4)
        model.addChapterAtPlayhead()
        #expect(model.placedChapters.map(\.start) == [0, 4])
        // Again near the same spot selects it instead of adding one.
        model.seek(toSource: 4.5)
        model.addChapterAtPlayhead()
        #expect(model.placedChapters.count == 2)
        #expect(model.selectedChapterID == model.placedChapters.last?.id)
        model.deleteSelected()
        #expect(model.placedChapters.count == 1)
    }
}
