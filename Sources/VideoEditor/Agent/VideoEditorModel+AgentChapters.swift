import AgentTools
import AppCore
import AutoEdit
import Foundation

/// Agent tools for chapters, title and summary (PRD AG-4, CH-1, CH-2).
extension VideoEditorModel {
    func agentGenerateChapters(_ tool: AgentTool, progress: @escaping AgentProgressHandler) async throws -> AgentToolResult {
        guard !isSuggestingChapters else { throw AgentError(.busy, "The editor is already suggesting chapters.") }
        let result = try await makeChapters(named: tool.stepName) { stage, fraction in
            progress(AgentProgress(progress: fraction ?? 0, total: fraction == nil ? nil : 1, message: stage))
        }
        var summary = result.count == 0
            ? "No chapters were suggested."
            : "\(result.suggestedBy) suggested \(result.count) chapters" + (result.title.isEmpty ? "." : " and the title “\(result.title)”.")
        if let notice = result.notice { summary += " \(notice)" }
        return AgentToolResult(summary, structured: [
            "suggested_by": .string(result.suggestedBy),
            "chapters": chaptersJSON(),
            "metadata": metadataJSON(),
        ])
    }

    func agentSetChapters(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard let items = a.array("chapters") else { throw AgentError.invalid("chapters", "give a list; an empty one removes them all.") }
        let time = editedTime
        var chapters: [(edited: Double, chapter: Chapter, field: String)] = []
        for (index, item) in items.enumerated() {
            let field = "chapters[\(index)]"
            guard let start = item["start"]?.numberValue else { throw AgentError.invalid("\(field).start", "is required, in edited seconds.") }
            let title = ChapterPass.clipped(item["title"]?.stringValue ?? "", to: ChapterPass.chapterTitleLimit)
            guard !title.isEmpty else { throw AgentError.invalid("\(field).title", "can't be empty.") }
            let description = ChapterPass.clipped(item["description"]?.stringValue ?? "", to: ChapterPass.descriptionLimit)
            let source = try time.source(start, field: "\(field).start")
            chapters.append((start, Chapter(start: source, title: title, description: description), field))
        }
        chapters.sort { $0.edited < $1.edited }
        for (earlier, later) in zip(chapters, chapters.dropFirst()) where later.edited - earlier.edited < Self.chapterSnap {
            throw AgentError(.outOfRange, "\(earlier.field) and \(later.field) start less than \(Int(Self.chapterSnap)) s apart.")
        }
        try agentEdit(tool) { project in
            project.chapters = chapters.map(\.chapter)
            project.metadata?.suggestedBy = nil
        }
        selectedChapterID = nil
        var summary = chapters.isEmpty ? "The chapters are removed." : "\(placedChapters.count) chapters are set."
        if let first = chapters.first, first.edited >= 0.5 { summary += " The first one starts at 0:00, as chapters always do." }
        return AgentToolResult(summary, structured: ["chapters": chaptersJSON()])
    }

    func agentSetMetadata(_ tool: AgentTool, _ a: AgentArguments) throws -> AgentToolResult {
        guard a.has("title") || a.has("summary") else { throw AgentError.invalid("title", "give a title, a summary, or both.") }
        let title = a.string("title").map { ChapterPass.clipped($0, to: ChapterPass.titleLimit) }
        let summary = a.string("summary").map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ChapterPass.summaryLimit)) }
        try agentEdit(tool) { project in
            var metadata = project.metadata ?? VideoMetadata()
            if let title { metadata.title = title }
            if let summary { metadata.summary = summary }
            project.metadata = metadata
        }
        let text = project.metadata?.title.isEmpty == false ? "The title is “\(project.metadata?.title ?? "")”." : "The summary is set."
        return AgentToolResult(text, structured: ["metadata": metadataJSON()])
    }

    // MARK: JSON

    /// The chapters on the edited timeline.
    func chaptersJSON() -> JSONValue {
        .array(placedChapters.map { chapter in
            [
                "id": .string(chapter.id.uuidString),
                "start": .number(chapter.start.rounded3),
                "end": .number(chapter.end.rounded3),
                "title": .string(chapter.hasTitle ? chapter.title : ""),
                "description": .string(chapter.description),
            ]
        })
    }

    func metadataJSON() -> JSONValue {
        guard let metadata = project.metadata else { return .null }
        return [
            "title": .string(metadata.title),
            "summary": .string(metadata.summary),
            "cover_time": metadata.coverTime.map { .number(editedTime.edited($0).rounded3) } ?? .null,
            "suggested_by": metadata.suggestedBy.map(JSONValue.string) ?? .null,
        ]
    }
}
