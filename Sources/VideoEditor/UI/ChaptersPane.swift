import DesignSystem
import SwiftUI

/// Chapters, title and summary (PRD CH-1, CH-2): suggested from the
/// transcript, then edited here. Times are on the edited timeline.
struct ChaptersSection: View {
    @Bindable var model: VideoEditorModel

    var body: some View {
        let metadata = model.project.metadata ?? VideoMetadata()
        Section("Video") {
            CommitField(title: "Title", value: metadata.title, commit: model.setVideoTitle)
            CommitField(title: "Summary", value: metadata.summary, axis: .vertical, commit: model.setVideoSummary)
                .lineLimit(2...6)
            CoverPreview(model: model)
            if let suggestedBy = metadata.suggestedBy {
                Text("Suggested by \(suggestedBy). Shown on the shared video's page.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        Section("Chapters") {
            suggestion
            let chapters = model.placedChapters
            if chapters.isEmpty, !model.isSuggestingChapters {
                Text("No chapters yet. Suggest them from the narration, or press M to add one at the playhead.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(chapters.enumerated()), id: \.element.id) { index, chapter in
                ChapterRow(model: model, chapter: chapter, isFirst: index == 0)
            }
            Button("Add at Playhead", systemImage: "plus") { model.addChapterAtPlayhead() }
                .help("Add a chapter where the playhead is (M)")
        }

        if !model.project.chapters.isEmpty {
            Section {
                Button("Remove All Chapters", role: .destructive) { model.removeAllChapters() }
            }
        }
    }

    @ViewBuilder private var suggestion: some View {
        switch model.chapterState {
        case let .running(stage, fraction):
            VStack(alignment: .leading, spacing: PK.Spacing.xs) {
                HStack {
                    Text(stage).font(.callout)
                    Spacer()
                    Button("Cancel", action: model.cancelChapterSuggestion)
                        .controlSize(.small)
                }
                if let fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
        case .idle, .failed:
            VStack(alignment: .leading, spacing: PK.Spacing.xs) {
                Button(model.project.chapters.isEmpty ? "Suggest Chapters" : "Suggest Again", systemImage: "sparkles") {
                    model.suggestChapters()
                }
                .disabled(!model.canSuggestChapters)
                Text(model.canSuggestChapters
                     ? "\(model.chapterSuggester) reads the transcript and suggests chapters, a title and a summary. Only the text is sent."
                     : "Chapters are suggested from the transcript, which needs macOS 26 to make.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if case let .failed(message) = model.chapterState {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let notice = model.chapterNotice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct ChapterRow: View {
    @Bindable var model: VideoEditorModel
    let chapter: PlacedChapter
    let isFirst: Bool

    var body: some View {
        let isSelected = model.selectedChapterID == chapter.id
        VStack(alignment: .leading, spacing: PK.Spacing.xxs) {
            HStack(spacing: PK.Spacing.s) {
                Button(Format.time(chapter.start, precise: false)) { model.selectChapter(chapter.id) }
                    .buttonStyle(.borderless)
                    .font(.callout.monospacedDigit())
                    .help("Go to this chapter")
                    .accessibilityLabel("Go to \(Format.time(chapter.start, precise: false))")
                CommitField(title: chapter.title, value: chapter.hasTitle ? chapter.title : "") {
                    model.setChapterTitle(chapter.id, to: $0)
                }
                .accessibilityLabel("Chapter title")
                Menu {
                    Button("Move to Playhead") { model.moveChapterToPlayhead(chapter.id) }
                        .disabled(isFirst)
                    Button("Delete", role: .destructive) { model.deleteChapter(chapter.id) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Chapter actions")
            }
            CommitField(title: "Description", value: chapter.description) {
                model.setChapterDescription(chapter.id, to: $0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, PK.Spacing.xxs)
        .listRowBackground(isSelected ? Color.accentColor.opacity(0.15) : nil)
    }
}

/// The cover as it will look (CH-4), redrawn shortly after edits settle.
private struct CoverPreview: View {
    @Bindable var model: VideoEditorModel
    @State private var image: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: PK.Spacing.xs) {
            ZStack {
                Rectangle().fill(.quaternary)
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: PK.Radius.control, style: .continuous))
            .accessibilityElement()
            .accessibilityLabel("Cover preview")
            HStack {
                Text(model.isCoverTimeChosen ? "Cover: frame at \(Format.time(model.coverTime, precise: false))" : "Cover: suggested frame")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu("Cover") {
                    Button("Use Playhead's Frame") { model.useFrameAsCover() }
                    Button("Use Suggested Frame") { model.useSuggestedCover() }
                        .disabled(!model.isCoverTimeChosen)
                    Divider()
                    Button("Save Cover…") { model.saveCoverAs() }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .task(id: model.project) {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            image = try? await model.coverImage(size: CGSize(width: 640, height: 360))
        }
    }
}

/// A text field that changes the project once, on Return or when it loses
/// focus, so typing doesn't make an undo step per key.
private struct CommitField: View {
    let title: String
    let value: String
    var axis: Axis = .horizontal
    let commit: (String) -> Void

    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(title, text: $draft, axis: axis)
            .textFieldStyle(.plain)
            .focused($isFocused)
            .onAppear { draft = value }
            .onChange(of: value) { if !isFocused { draft = value } }
            .onChange(of: isFocused) { if !isFocused, draft != value { commit(draft) } }
            .onSubmit { if draft != value { commit(draft) } }
    }
}
