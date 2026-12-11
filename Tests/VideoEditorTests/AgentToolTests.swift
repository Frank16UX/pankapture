import AgentTools
import AppCore
import Foundation
import Testing
@testable import VideoEditor

/// Agent tools on a loaded editor (PRD AG-3–AG-7): edited-seconds times,
/// one named undo step per call, checks before changes, and Stop.
@MainActor
@Suite("Agent tools", .timeLimit(.minutes(2)))
struct AgentToolTests {
    /// A loaded editor on a 10 s test movie with a microphone-like track.
    private func editor() async throws -> (VideoEditorModel, URL) {
        let directory = try TestMovie.temporaryDirectory()
        let movie = try await TestMovie.make(TestMovie.Spec(duration: 10, audioAmplitudes: [0.2]), in: directory)
        let model = VideoEditorModel(url: movie, store: ProjectStore(directory: directory.appendingPathComponent("Edits")))
        await model.load()
        #expect(model.media != nil)
        return (model, directory)
    }

    private func call(_ model: VideoEditorModel, _ name: String, _ arguments: JSONValue = [:]) async throws -> AgentToolResult {
        let tool = try #require(AgentToolCatalog.tool(named: name))
        let checked = try AgentArguments.checked(arguments.setting("id", to: "test"), for: tool)
        return await model.runAgentCall(tool, checked, progress: { _ in })
    }

    @Test func aCallIsOneUndoStepNamedAfterTheTool() async throws {
        let (model, directory) = try await editor()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await call(model, "cut", ["ranges": [["start": 1, "end": 2], ["start": 5, "end": 6]]])
        #expect(!result.isError)
        #expect(abs(model.project.timeline.outputDuration - 8) < 0.01)
        #expect(model.undoActionName == "Agent: Cut")
        #expect(result.structured?["duration"]?.numberValue.map { abs($0 - 8) < 0.01 } == true)

        // Both cuts go back together.
        model.undo()
        #expect(abs(model.project.timeline.outputDuration - 10) < 0.01)
        #expect(!model.canUndo)
        #expect(model.redoActionName == "Agent: Cut")
    }

    @Test func timesAreTheEditedVideosTimes() async throws {
        let (model, directory) = try await editor()
        defer { try? FileManager.default.removeItem(at: directory) }

        _ = try await call(model, "cut", ["ranges": [["start": 0, "end": 2]]])
        // Edited 1…2 s plays source 3…4 s now.
        let added = try await call(model, "add_zoom", ["range": ["start": 1, "end": 2], "mode": "manual", "center": ["x": 0.25, "y": 0.25]])
        #expect(!added.isError)
        let zoom = try #require(model.project.zooms.first)
        #expect(abs(zoom.range.start - 3) < 0.01)
        #expect(abs(zoom.range.end - 4) < 0.01)
        #expect(zoom.mode == .fixed)

        // And it reads back in edited seconds.
        let state = try await call(model, "get_project")
        let range = state.structured?["zooms"]?.arrayValue?.first?["range"]
        #expect(range?["start"]?.numberValue.map { abs($0 - 1) < 0.01 } == true)
        #expect(range?["end"]?.numberValue.map { abs($0 - 2) < 0.01 } == true)
    }

    @Test func aRefusalChangesNothingAndSaysWhy() async throws {
        let (model, directory) = try await editor()
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = model.project

        // The second range is past the end: the first isn't cut either.
        let result = try await call(model, "cut", ["ranges": [["start": 1, "end": 2], ["start": 9, "end": 12]]])
        #expect(result.error?.code == .outOfRange)
        #expect(result.error?.message.contains("past the end") == true)
        #expect(model.project == before)
        #expect(!model.canUndo)

        let missing = try await call(model, "remove_zoom", ["zoom_id": .string(UUID().uuidString)])
        #expect(missing.error?.code == .notFound)
    }

    @Test func stopRefusesCallsUntilResume() async throws {
        let (model, directory) = try await editor()
        defer { try? FileManager.default.removeItem(at: directory) }

        model.stopAgent()
        let refused = try await call(model, "split", ["time": 4])
        #expect(refused.error?.code == .stopped)
        #expect(model.project.splits.isEmpty)
        #expect(model.isAgentPresent)

        model.resumeAgent()
        let split = try await call(model, "split", ["time": 4])
        #expect(!split.isError)
        #expect(model.project.splits.count == 1)
        #expect(model.isAgentPresent)
    }

    @Test func framesAndContactSheetsArePNGs() async throws {
        let (model, directory) = try await editor()
        defer { try? FileManager.default.removeItem(at: directory) }
        let signature = Data([0x89, 0x50, 0x4E, 0x47])

        let frame = try await call(model, "get_frame", ["time": 1, "width": 128])
        #expect(!frame.isError, "\(frame.error?.message ?? "")")
        #expect(frame.images.first?.data.prefix(4) == signature)
        #expect(frame.structured?["width"]?.numberValue == 128)

        let sheet = try await call(model, "get_contact_sheet", ["count": 4, "width": 400])
        #expect(!sheet.isError, "\(sheet.error?.message ?? "")")
        #expect(sheet.images.first?.data.prefix(4) == signature)
        #expect(sheet.structured?["times"]?.arrayValue?.count == 4)

        // PK_SNAPSHOT_DIR=/some/folder writes them there for a look.
        if let folder = ProcessInfo.processInfo.environment["PK_SNAPSHOT_DIR"] {
            try frame.images.first?.data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("agent-frame.png"))
            try sheet.images.first?.data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("agent-contact-sheet.png"))
        }

        let camera = try await call(model, "get_frame", ["time": 1, "layer": "camera"])
        #expect(camera.error?.code == .notFound)
    }

    @Test func clipsArePlacedInEditedTime() async throws {
        let (model, directory) = try await editor()
        defer { try? FileManager.default.removeItem(at: directory) }
        let picture = MediaItem(kind: .picture, fileName: "agent-test.png", name: "Diagram", duration: 0, size: CGSize(width: 64, height: 36))
        model.edit { $0.addMedia(picture) }
        _ = try await call(model, "cut", ["ranges": [["start": 0, "end": 1]]])

        let placed = try await call(model, "place_clip", [
            "media_id": .string(picture.id.uuidString), "start": 2, "duration": 2, "role": "full_frame", "crossfade": 0.2,
        ])
        #expect(!placed.isError, "\(placed.error?.message ?? "")")
        let clip = try #require(model.project.clips.first)
        #expect(abs(clip.range.start - 3) < 0.01)
        #expect(abs(clip.range.end - 5) < 0.01)
        #expect(clip.role == .fullFrame)
        #expect(model.undoActionName == "Agent: Place Clip")

        let overlapping = try await call(model, "place_clip", ["media_id": .string(picture.id.uuidString), "start": 2.5, "role": "screen"])
        #expect(overlapping.error?.code == .outOfRange)

        let removed = try await call(model, "remove_clip", ["clip_id": .string(clip.id.uuidString)])
        #expect(!removed.isError)
        #expect(model.project.clips.isEmpty)
        #expect(model.project.media.count == 1)
    }

    @Test func undoAndRedoNameTheirSteps() {
        var history = UndoHistory<Int>()
        history.record(1, name: "Agent: Trim")
        history.record(2)
        #expect(history.undoName == nil)
        let first = history.undo(current: 3)
        #expect(first == 2)
        #expect(history.undoName == "Agent: Trim")
        #expect(history.redoName == nil)
        let second = history.undo(current: 2)
        #expect(second == 1)
        #expect(history.redoName == "Agent: Trim")
    }

    @Test func editedTimeSnapsAtJoins() throws {
        var project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/agent-test.mov"), sourceDuration: 10)
        let cut = project.addCut(TimeRange(start: 4, end: 6))
        #expect(cut)
        let time = EditedTime(project.timeline)
        #expect(abs(time.duration - 8) < 1e-9)
        // At the join: a start is the footage after it, an end the footage before.
        #expect(try abs(time.source(4, field: "t") - 6) < 1e-9)
        #expect(try abs(time.sourceEnd(4, field: "t") - 4) < 1e-9)
        let span = try time.sourceSpan((3, 5), field: "range")
        #expect(abs(span.start - 3) < 1e-9 && abs(span.end - 7) < 1e-9)
        #expect(try time.sourcePieces((3, 5), field: "range").count == 2)
        #expect(throws: AgentError.self) { try time.source(8.5, field: "t") }
        #expect(time.edited(TimeRange(start: 4.5, end: 5.5)) == nil)
    }
}
