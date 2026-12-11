import AppCore
import CoreGraphics
import Foundation
import Testing
@testable import AutoEdit
@testable import PankaptureEval

@Suite("Zoom evaluation")
struct ZoomEvalTests {
    private func label(_ start: Double, _ end: Double, _ kind: ZoomLabel.Kind, _ note: String = "") -> ZoomLabel {
        ZoomLabel(range: TimeRange(start: start, end: end), kind: kind, note: note)
    }

    @Test func parsesZoomLabels() throws {
        let labels = try ZoomLabel.parse("""
        start\tend\tkind\tnote
        0:12.0\t0:16.5\tzoom\tfills in the name field
        # the Dock
        0:03.0\t0:04.0\tno_zoom\topens the browser from the Dock
        0:30.0\t0:32.0\tzoom\tmaybe? quick toggle
        """)
        #expect(labels.map(\.kind) == [.noZoom, .zoom, .zoom])
        #expect(labels[1].range == TimeRange(start: 12, end: 16.5))
        #expect(labels[2].isUnsure)
        #expect(throws: LabelParser.ParseError.self) { try ZoomLabel.parse("0:01\t0:02\tretake") }
    }

    @Test func scoresFoundWrongSplitAndExtra() {
        let labels = [
            label(10, 14, .zoom),          // covered 3 of 4 s by one zoom: found
            label(20, 24, .zoom),          // covered 1 of 4 s: missed
            label(30, 34, .zoom),          // covered by two zooms: found, split
            label(40, 42, .noZoom),        // zoomed for 1.5 of 2 s: wrong
            label(50, 52, .noZoom),        // untouched
            label(60, 62, .zoom, "?"),     // unsure: not scored
        ]
        let zooms = [
            TimeRange(start: 9.5, end: 13),
            TimeRange(start: 23, end: 24.5),
            TimeRange(start: 29.5, end: 31.5),
            TimeRange(start: 32, end: 35),
            TimeRange(start: 40.5, end: 43),
            TimeRange(start: 70, end: 72),
        ]
        let score = ZoomScorer.score(zooms: zooms, labels: labels)
        #expect(score.wanted == 3)
        #expect(score.found == 2)
        #expect(score.missed.map(\.range.start) == [20])
        #expect(score.split == 1)
        #expect(score.avoid == 2 && score.wrong == 1)
        #expect(score.zooms == 6)
        #expect(score.onTarget == 4)
        #expect(score.extra == [TimeRange(start: 40.5, end: 43), TimeRange(start: 70, end: 72)])
        #expect(score.leads == [0.5, 0.5])
        #expect(score.medianLead == 0.5)
    }

    @Test func coverageCountsOverlapsOnce() {
        let range = TimeRange(start: 0, end: 10)
        #expect(abs(ZoomScorer.coverage(of: range, by: [TimeRange(start: 2, end: 6), TimeRange(start: 4, end: 8)]) - 0.6) < 1e-12)
        #expect(ZoomScorer.coverage(of: range, by: [TimeRange(start: -5, end: 20)]) == 1)
        #expect(ZoomScorer.coverage(of: range, by: []) == 0)
    }

    @Test func clicksOnlyScoresTheRecordingAsAnOlderOne() {
        let sidecar = RecordingSidecar(
            videoSize: CGSize(width: 100, height: 100), duration: 30,
            clicks: [RecordingSidecar.Click(time: 2, location: CGPoint(x: 0.5, y: 0.01), context: .menuBar)],
            typing: [.init(start: 5, end: 9)]
        )
        let sample = ZoomSample(name: "x", split: "dev", recording: URL(fileURLWithPath: "/x.mov"), sidecar: sidecar,
                                pointer: PointerPath(samples: [.init(time: 0, location: .zero)]), labels: [])
        let full = ZoomVariant.all[0].activity(sample, change: [0.5])
        #expect(full.sidecar.hasActivityLog && !full.pointer.isEmpty && full.clickChange == [0.5])
        let older = ZoomVariant.all[3].activity(sample, change: [0.5])
        #expect(!older.sidecar.hasActivityLog && older.pointer.isEmpty && older.sidecar.typing.isEmpty)
        #expect(older.sidecar.clicks.first?.context == nil && older.clickChange == [0.5])
        #expect(ZoomVariant.all[4].activity(sample, change: [0.5]).clickChange.isEmpty)
    }

    @Test func loadsASampleFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ZoomEvalTests-\(UUID().uuidString)/01-forms")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let movie = folder.appendingPathComponent("Recording.mov")
        try Data().write(to: movie)
        let sidecar = RecordingSidecar(videoSize: CGSize(width: 10, height: 10), duration: 20,
                                       clicks: [RecordingSidecar.Click(time: 1, location: CGPoint(x: 0.5, y: 0.5))])
        try JSONEncoder().encode(sidecar).write(to: folder.appendingPathComponent("Recording.mov.json"))
        let pointer = PointerPath(samples: [.init(time: 0, location: CGPoint(x: 0.25, y: 0.5))])
        try pointer.encoded.write(to: folder.appendingPathComponent("Recording.mov.pointer"))
        try "start\tend\tkind\tnote\n0:01.0\t0:03.0\tzoom\t\n".write(to: folder.appendingPathComponent("zooms.tsv"), atomically: true, encoding: .utf8)

        let sample = try ZoomSample.load(directory: folder, split: "dev")
        #expect(sample.id == "dev/01-forms")
        #expect(sample.sidecar == sidecar)
        #expect(sample.pointer == pointer)
        #expect(sample.labels.count == 1)
    }

    @Test func suggestionsWriteAsLabels() throws {
        let text = ZoomEvaluation.tsv([TimeRange(start: 4.5, end: 10)])
        #expect(try ZoomLabel.parse(text).map(\.range) == [TimeRange(start: 4.5, end: 10)])
    }

    @Test func zoomCommandOptions() throws {
        let options = try #require(try ZoomEvalOptions.parse(["--dir", "/tmp/eval", "--split", "all", "--only", "01"], environment: [:]))
        #expect(options.directory.path == "/tmp/eval")
        #expect(options.split == "all" && options.only == "01")
        #expect(throws: Options.UsageError.self) { try ZoomEvalOptions.parse(["--split", "x"], environment: [:]) }
    }
}
