import Foundation

/// The recording's name (VE-19): kept in the capture history, where the
/// file keeps its own name (ADR-47), so the editor can rename at any time,
/// not only when exporting.
extension VideoEditorModel {
    /// The file's own name, without the extension.
    var fileName: String { sourceURL.deletingPathExtension().lastPathComponent }

    /// Looks the recording up in the capture history: its name there becomes
    /// the title, and the title becomes editable.
    func loadName() async {
        guard let nameLookup, let found = await nameLookup(sourceURL) else { return }
        name = found
        canRename = true
    }

    /// Renames the recording in the capture history. An empty name goes back
    /// to the file name. Renames are saved in order.
    func rename(to newName: String) {
        guard canRename, let onRename else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = trimmed.isEmpty ? fileName : trimmed
        guard updated != name else { return }
        name = updated
        let previous = renameTask
        let url = sourceURL
        renameTask = Task {
            await previous?.value
            await onRename(url, trimmed)
        }
    }

    /// The exported file's name: the recording's name once it's renamed.
    /// Until then it's the file's own timestamp, and an export gets a new
    /// one (the time of the export), as before VE-19: reusing the old
    /// timestamp would clash with the copy saved when recording.
    var exportBaseName: String? { name == fileName ? nil : name }
}
