import AgentTools
import AIProviders
import AppCore
import AutoEdit
import Foundation
import Transcription

/// What a chapter suggestion did.
struct ChapterSuggestion {
    var count: Int
    /// A provider's name or "Built-in rules".
    var suggestedBy: String
    var title: String
    var notice: String?
}

/// Chapters, title and summary (PRD CH-1, CH-2, AI-9; ADR-53). Every change
/// is an undoable project edit.
extension VideoEditorModel {
    /// A chapter added at the playhead lands on an existing one when it's
    /// closer than this, seconds.
    static let chapterSnap = 1.0
    /// A suggested chapter starts this much before its first word, so the
    /// breath before it plays (never before the previous word's end).
    static let chapterLeadIn = 0.2

    var placedChapters: [PlacedChapter] { project.placedChapters(timeline: timeline) }

    var isSuggestingChapters: Bool {
        if case .running = chapterState { return true }
        return false
    }

    /// Suggesting needs a transcript, or transcribing one (macOS 26).
    var canSuggestChapters: Bool {
        if let transcript = agentTranscript(), !transcript.words.isEmpty { return true }
        return isAutoEditAvailable && microphoneTrack != nil
    }

    /// Who the next suggestion asks: the auto-edit provider, else the rules.
    var chapterSuggester: String { autoEditProvider?.displayName ?? "Built-in rules" }

    // MARK: Suggesting

    /// The pane's Suggest button.
    func suggestChapters() {
        guard !isSuggestingChapters else { return }
        chapterNotice = nil
        chapterState = .running(stage: "Reading the transcript…", fraction: nil)
        chapterTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.makeChapters(named: "Suggest Chapters") { [weak self] stage, fraction in
                    Task { @MainActor in
                        guard let self, self.isSuggestingChapters else { return }
                        self.chapterState = .running(stage: stage, fraction: fraction)
                    }
                }
                self.chapterNotice = result.notice
                self.chapterState = .idle
            } catch {
                if error is CancellationError || Task.isCancelled {
                    self.chapterState = .idle
                } else {
                    let message = (error as? AgentError)?.message ?? error.localizedDescription
                    self.chapterState = .failed(message)
                    Log.editor.error("Chapters failed: \(message, privacy: .public)")
                }
            }
        }
    }

    func cancelChapterSuggestion() {
        chapterTask?.cancel()
        chapterTask = nil
        chapterState = .idle
    }

    /// Suggests chapters, a title and a summary from the transcript
    /// (transcribing first if there's none) and applies them as one undo
    /// step named `name`. The person's title and summary are replaced only by
    /// a provider's; the rules leave them alone.
    func makeChapters(named name: String, progress: @escaping @Sendable (String, Double?) -> Void) async throws -> ChapterSuggestion {
        let transcript = try await agentTranscriptOrTranscribe { update in
            progress(update.message ?? "Transcribing…", update.total.map { update.progress / max($0, 1) })
        }
        let timeline = project.timeline
        let sentences = Self.sentences(transcript.words, timeline: timeline, includeRemoved: false)
        guard !sentences.isEmpty else {
            throw AgentError(.notFound, "Nothing narrated plays in the edited video, so there's nothing to make chapters from.")
        }
        let breaks = Self.sectionBreaks(transcript, autoEdit: project.autoEdit)
        let input = ChapterPass.Input(
            sentences: sentences.map { sentence in
                ChapterPass.Sentence(start: timeline.nearestOutputTime(forSource: transcript.words[sentence.words.lowerBound].start),
                                     text: sentence.text, followsSectionBreak: breaks.contains(sentence.words.lowerBound - 1))
            },
            duration: timeline.outputDuration, language: transcript.language
        )

        let proposal: ChapterPass.Proposal
        var suggestedBy = "Built-in rules"
        var notice: String?
        if let provider = autoEditProvider {
            let providerName = provider.displayName
            progress("Asking \(providerName)…", nil)
            // Detached: the key is read off the main actor (ADR-41).
            let work = Task.detached(priority: .userInitiated) {
                try await ChapterPass.run(input, configuration: provider, apiKey: AISettings.apiKey(for: provider.presetID))
            }
            let outcome = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            proposal = outcome.proposal
            if let error = outcome.error {
                notice = "\(providerName) couldn't be used, so section breaks suggest where chapters start. \(error)"
            } else {
                suggestedBy = providerName
                notice = outcome.report.warnings.isEmpty ? nil : outcome.report.warnings.joined(separator: " ")
            }
        } else {
            proposal = ChapterPass.rules(input)
            notice = proposal.warnings.isEmpty ? nil : proposal.warnings.joined(separator: " ")
        }
        try Task.checkCancellation()
        guard !proposal.chapters.isEmpty else {
            return ChapterSuggestion(count: 0, suggestedBy: suggestedBy, title: project.metadata?.title ?? "", notice: notice)
        }

        let words = transcript.words
        let chapters = proposal.chapters.map { chapter -> Chapter in
            let first = sentences[chapter.sentence].words.lowerBound
            let start = chapter.sentence == 0
                ? timeline.sourceTime(forOutput: 0)
                : max(first > 0 ? words[first - 1].end : 0, words[first].start - Self.chapterLeadIn)
            return Chapter(start: start, title: chapter.title, description: chapter.description)
        }
        edit(named: name) { project in
            project.chapters = chapters
            var metadata = project.metadata ?? VideoMetadata()
            if !proposal.title.isEmpty { metadata.title = proposal.title }
            if !proposal.summary.isEmpty { metadata.summary = proposal.summary }
            metadata.suggestedBy = suggestedBy
            project.metadata = metadata
        }
        selectedChapterID = nil
        return ChapterSuggestion(count: placedChapters.count, suggestedBy: suggestedBy,
                                 title: project.metadata?.title ?? "", notice: notice)
    }

    /// The words that section-break pauses (AE-2) follow: auto-edit's judged
    /// pauses when it ran, otherwise the rules over the transcript's gaps.
    static func sectionBreaks(_ transcript: Transcript, autoEdit: AutoEditLayer?) -> Set<Int> {
        if let layer = autoEdit, !layer.pauses.isEmpty {
            return Set(layer.pauses.filter { $0.pause.kind == .section }.map(\.pause.afterWord))
        }
        let pauses = PauseDetector.detect(words: transcript.words, envelope: nil).pauses
        return Set(RuleBasedEditor.classify(pauses, transcript: transcript).filter { $0.kind == .section }.map(\.afterWord))
    }

    // MARK: Editing (CH-1, CH-2)

    /// Adds a chapter where the playhead is, or selects the one already
    /// there. The first chapter added after the start gets one at the start
    /// too, since chapters always begin at 0.
    func addChapterAtPlayhead() {
        let output = timeline.nearestOutputTime(forSource: playhead)
        clearSelection()
        if let existing = placedChapters.first(where: { abs($0.start - output) < Self.chapterSnap }) {
            selectedChapterID = existing.id
            return
        }
        let chapter = Chapter(start: timeline.sourceTime(forOutput: output))
        edit { project in
            if project.chapters.isEmpty, output >= Self.chapterSnap {
                project.chapters.append(Chapter(start: project.timeline.sourceTime(forOutput: 0)))
            }
            project.chapters.append(chapter)
            project.chapters.sort { $0.start < $1.start }
        }
        selectedChapterID = chapter.id
    }

    func setChapterTitle(_ id: UUID, to title: String) {
        updateChapter(id) { $0.title = ChapterPass.clipped(title, to: ChapterPass.chapterTitleLimit) }
    }

    func setChapterDescription(_ id: UUID, to text: String) {
        updateChapter(id) { $0.description = ChapterPass.clipped(text, to: ChapterPass.descriptionLimit) }
    }

    /// Moves a chapter's start to the playhead (not the first chapter's).
    func moveChapterToPlayhead(_ id: UUID) {
        guard placedChapters.first?.id != id else { return }
        let output = timeline.nearestOutputTime(forSource: playhead)
        guard output > 0, !placedChapters.contains(where: { $0.id != id && abs($0.start - output) < Self.chapterSnap }) else { return }
        let start = timeline.sourceTime(forOutput: output)
        updateChapter(id) { $0.start = start }
    }

    func deleteChapter(_ id: UUID) {
        edit { $0.chapters.removeAll { $0.id == id } }
        if selectedChapterID == id { selectedChapterID = nil }
    }

    func removeAllChapters() {
        edit { $0.chapters = [] }
        selectedChapterID = nil
    }

    func selectChapter(_ id: UUID) {
        clearSelection()
        selectedChapterID = id
        guard let chapter = placedChapters.first(where: { $0.id == id }) else { return }
        seek(toSource: timeline.sourceTime(forOutput: chapter.start))
    }

    func setVideoTitle(_ title: String) {
        let clipped = ChapterPass.clipped(title, to: ChapterPass.titleLimit)
        edit(coalescingKey: "video.title") { project in
            var metadata = project.metadata ?? VideoMetadata()
            metadata.title = clipped
            project.metadata = metadata
        }
    }

    func setVideoSummary(_ summary: String) {
        let clipped = String(summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ChapterPass.summaryLimit))
        edit(coalescingKey: "video.summary") { project in
            var metadata = project.metadata ?? VideoMetadata()
            metadata.summary = clipped
            project.metadata = metadata
        }
    }

    private func updateChapter(_ id: UUID, _ change: (inout Chapter) -> Void) {
        edit { project in
            guard let index = project.chapters.firstIndex(where: { $0.id == id }) else { return }
            change(&project.chapters[index])
            project.chapters.sort { $0.start < $1.start }
        }
    }
}
