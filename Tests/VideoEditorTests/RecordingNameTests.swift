import Foundation
import Synchronization
import Testing
@testable import VideoEditor

/// Renaming a recording from the editor (VE-19).
@MainActor
@Suite("Recording name")
struct RecordingNameTests {
    private let url = URL(fileURLWithPath: "/tmp/Pankapture 2026-12-17 at 13.27.32.mp4")

    @Test func titleIsTheFileNameUntilTheHistoryHasTheRecording() async {
        let model = VideoEditorModel(url: url)
        #expect(model.name == "Pankapture 2026-12-17 at 13.27.32")
        model.nameLookup = { _ in nil }
        await model.loadName()
        #expect(!model.canRename)
        model.rename(to: "Ignored")
        #expect(model.name == "Pankapture 2026-12-17 at 13.27.32")
        #expect(model.exportBaseName == nil)
    }

    @Test func renamesAreSavedInOrderAndNameTheExport() async {
        let model = VideoEditorModel(url: url)
        let saved = Mutex<[String]>([])
        model.nameLookup = { _ in "Sales report" }
        model.onRename = { _, name in saved.withLock { $0.append(name) } }
        await model.loadName()
        #expect(model.canRename)
        #expect(model.name == "Sales report")

        model.rename(to: "  Sales report walkthrough ")
        #expect(model.name == "Sales report walkthrough")
        #expect(model.exportBaseName == "Sales report walkthrough")
        // Empty goes back to the file name.
        model.rename(to: "")
        #expect(model.name == "Pankapture 2026-12-17 at 13.27.32")
        #expect(model.exportBaseName == nil)
        await model.renameTask?.value
        #expect(saved.withLock { $0 } == ["Sales report walkthrough", ""])
    }
}
