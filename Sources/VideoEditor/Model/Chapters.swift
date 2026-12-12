import Foundation

/// A part of the video (PRD CH-1, ADR-53). Its start is in source seconds,
/// so it follows cuts; `VideoEditProject.placedChapters` puts it on the
/// edited timeline.
public struct Chapter: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    /// Source seconds.
    public var start: Double
    /// Empty until someone names it (the rules leave titles to the person).
    public var title: String
    public var description: String

    public init(id: UUID = UUID(), start: Double, title: String = "", description: String = "") {
        self.id = id
        self.start = start
        self.title = title
        self.description = description
    }
}

/// The video's title and summary (CH-2) and its cover (CH-4).
public struct VideoMetadata: Codable, Hashable, Sendable {
    public var title: String
    public var summary: String
    /// The cover's frame, source seconds; `nil` uses the suggested frame.
    public var coverTime: Double?
    /// What suggested the chapters, title and summary: a provider's name or
    /// "Built-in rules". `nil` when the person wrote them.
    public var suggestedBy: String?

    public init(title: String = "", summary: String = "", coverTime: Double? = nil, suggestedBy: String? = nil) {
        self.title = title
        self.summary = summary
        self.coverTime = coverTime
        self.suggestedBy = suggestedBy
    }

    public var isEmpty: Bool { title.isEmpty && summary.isEmpty && coverTime == nil }
}

/// A chapter on the edited timeline, as exports and the site show it.
public struct PlacedChapter: Hashable, Sendable, Identifiable {
    public var id: UUID
    /// Edited seconds.
    public var start: Double
    public var end: Double
    /// The chapter's title, or "Chapter N" when it has none.
    public var title: String
    public var description: String
    public var hasTitle: Bool
}

extension VideoEditProject {
    /// Chapters closer than this on the edited timeline collapse into the
    /// later one (its start survived the cut that moved the earlier one).
    static let chapterCollapse = 0.5

    /// The chapters on the edited timeline, in order: the first starts at 0;
    /// a chapter whose start was cut begins where the video resumes; one
    /// that would start at the very end is dropped.
    public func placedChapters(timeline: Timeline? = nil) -> [PlacedChapter] {
        let timeline = timeline ?? self.timeline
        let duration = timeline.outputDuration
        guard duration > 0 else { return [] }
        let mapped = chapters
            .map { (chapter: $0, start: timeline.nearestOutputTime(forSource: $0.start)) }
            .sorted { ($0.start, $0.chapter.start) < ($1.start, $1.chapter.start) }
        var kept: [(chapter: Chapter, start: Double)] = []
        for item in mapped where item.start < duration - Self.chapterCollapse {
            if let last = kept.last, item.start - last.start < Self.chapterCollapse { kept.removeLast() }
            kept.append(item)
        }
        guard !kept.isEmpty else { return [] }
        kept[0].start = 0
        return kept.enumerated().map { index, item in
            let title = item.chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return PlacedChapter(
                id: item.chapter.id, start: item.start,
                end: index + 1 < kept.count ? kept[index + 1].start : duration,
                title: title.isEmpty ? "Chapter \(index + 1)" : title,
                description: item.chapter.description, hasTitle: !title.isEmpty
            )
        }
    }
}

/// Chapter files for players and the site (CH-3, ADR-53).
public enum ChapterFiles {
    /// WebVTT chapters: one cue per chapter, its title as the text.
    public static func webVTT(_ chapters: [PlacedChapter]) -> String {
        var text = "WEBVTT\n"
        for (index, chapter) in chapters.enumerated() {
            text += "\n\(index + 1)\n\(timestamp(chapter.start)) --> \(timestamp(chapter.end))\n"
            text += chapter.title.replacingOccurrences(of: "-->", with: "→") + "\n"
        }
        return text
    }

    /// `HH:MM:SS.mmm`.
    public static func timestamp(_ seconds: Double) -> String {
        let millis = Int((max(0, seconds) * 1000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", millis / 3_600_000, millis / 60000 % 60, millis / 1000 % 60, millis % 1000)
    }

    /// JSON for the site: title, description and start, edited seconds.
    public static func json(_ chapters: [PlacedChapter]) throws -> Data {
        struct Entry: Encodable {
            var title: String
            var description: String
            var start: Double
        }
        let entries = chapters.map { Entry(title: $0.title, description: $0.description, start: ($0.start * 1000).rounded() / 1000) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(entries)
    }
}
