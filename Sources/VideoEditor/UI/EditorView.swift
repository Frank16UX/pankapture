import DesignSystem
import SwiftUI

/// The editor window's content (VE-18): a skeleton of the editor at once,
/// then the editor. The recording starts loading right away, while the
/// editor is built; the first editor of a launch takes a moment to build.
struct EditorWindowContent: View {
    @Bindable var model: VideoEditorModel

    var body: some View {
        Group {
            if model.isEditorMounted {
                EditorView(model: model)
            } else {
                EditorSkeleton(model: model)
            }
        }
        .task { await model.load() }
        .task { await model.loadName() }
    }
}

/// Root of the editor window: preview + transport + timeline, inspector (with
/// its pane rail) on the trailing side, actions in the window toolbar.
struct EditorView: View {
    @Bindable var model: VideoEditorModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: PK.Spacing.m) {
                PreviewArea(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .bottom) { ExportStatusView(model: model) }
                    .overlay(alignment: .bottom) { ShareStatusView(model: model) }
                    .overlay(alignment: .top) { AgentIndicator(model: model) }
                    // Dropped media cover the recording from the playhead (MD-1).
                    .dropDestination(for: URL.self) { urls, _ in
                        model.importMedia(urls, placeAt: model.playhead)
                        return true
                    }
                TransportBar(model: model)
                TimelineView(model: model)
            }
            .padding(PK.Spacing.l)

            Divider()

            InspectorView(model: model)
        }
        .frame(minWidth: 1000, minHeight: 600)
        // The name is shown (and renamed) in the toolbar (VE-19); the window
        // keeps it as its title for the Window menu and Mission Control.
        .navigationTitle(model.name)
        .toolbar(removing: .title)
        .toolbar { toolbarContent }
        .sheet(isPresented: $model.isShowingExportSheet) {
            ExportSheet(model: model)
        }
        .alert(model.agentShareRequest?.title ?? "", isPresented: Binding(
            get: { model.agentShareRequest != nil },
            set: { if !$0 { model.answerAgentShareRequest(false) } }
        ), presenting: model.agentShareRequest) { request in
            Button(request.confirm) { model.answerAgentShareRequest(true) }
            Button("Don't Allow", role: .cancel) { model.answerAgentShareRequest(false) }
        } message: { request in
            Text(request.message)
        }
        .onAppear { model.editorDidAppear() }
        .alert("Couldn't Save the Edits", isPresented: Binding(
            get: { model.saveError != nil },
            set: { if !$0 { model.saveError = nil } }
        )) {
            Button("OK") { model.saveError = nil }
        } message: {
            Text(model.saveError ?? "")
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            RecordingNameField(model: model)
        }
        ToolbarItemGroup {
            Button("Undo", systemImage: "arrow.uturn.backward", action: model.undo)
                .disabled(!model.canUndo)
                .help(model.undoActionName.map { "Undo \($0) — ⌘Z" } ?? "Undo — ⌘Z")
            Button("Redo", systemImage: "arrow.uturn.forward", action: model.redo)
                .disabled(!model.canRedo)
                .help(model.redoActionName.map { "Redo \($0) — ⇧⌘Z" } ?? "Redo — ⇧⌘Z")
        }
        ToolbarItemGroup {
            Button("Split", systemImage: "scissors", action: model.splitAtPlayhead)
                .disabled(model.media == nil)
                .help("Split at Playhead — S")
            Button("Delete", systemImage: "trash", action: model.deleteSelected)
                .disabled(model.selection == nil && model.selectedZoomID == nil && model.selectedCameraLayoutID == nil
                    && model.selectedClipID == nil)
                .help("Delete the Selected Segment or Zoom — ⌫")
            Button("Add Zoom", systemImage: "plus.magnifyingglass", action: model.addZoomAtPlayhead)
                .disabled(model.media == nil)
                .help("Add Zoom at Playhead — Z")
            Button("Auto Zoom", systemImage: "wand.and.stars", action: model.applyAutoZoom)
                .disabled(model.clickCount == 0)
                .help("Auto Zoom from Recorded Clicks")
        }
        ToolbarItem {
            Button("Save", systemImage: "square.and.arrow.down") { model.save() }
                .disabled(!model.hasUnsavedChanges)
                .help("Save Edits — ⌘S")
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Export…", systemImage: "square.and.arrow.up") {
                model.exportTarget = .file
                model.isShowingExportSheet = true
            }
            .disabled(model.media == nil || model.isExporting)
            .help("Export MP4 or GIF, or Publish to Your Site — ⌘E")
        }
    }
}

/// The editor's layout in placeholder shapes, while the editor is built.
/// The recording's name at the leading edge of the toolbar (VE-19). Once
/// the recording is in the capture history, where the name is kept, click
/// it to rename: Return or clicking away saves, Escape cancels.
private struct RecordingNameField: View {
    let model: VideoEditorModel
    @State private var draft = ""
    @State private var isEditing = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            if isEditing {
                TextField("Name", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 220, idealWidth: 320)
                    .focused($isFocused)
                    .onSubmit(commit)
                    .onExitCommand { isEditing = false }
                    .onChange(of: isFocused) { _, focused in if !focused { commit() } }
                    .accessibilityLabel("Recording name")
            } else if model.canRename {
                Button(action: beginEditing) {
                    Text(model.name).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Rename this recording (the file keeps its name)")
                .accessibilityLabel("Recording name, \(model.name)")
                .accessibilityHint("Renames the recording")
            } else {
                Text(model.name).lineLimit(1).truncationMode(.middle)
            }
        }
        .font(.headline)
        .padding(.horizontal, PK.Spacing.s)
    }

    private func beginEditing() {
        draft = model.name
        isEditing = true
        isFocused = true
    }

    private func commit() {
        guard isEditing else { return }
        isEditing = false
        model.rename(to: draft)
    }
}

private struct EditorSkeleton: View {
    let model: VideoEditorModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: PK.Spacing.m) {
                RoundedRectangle(cornerRadius: PK.Radius.thumbnail, style: .continuous)
                    .fill(.black)
                    .overlay { LoadingStatus(model: model) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                bar(height: 28)
                VStack(spacing: PK.Spacing.xs) {
                    bar(height: TimelineView.rulerHeight)
                    bar(height: TimelineView.filmstripHeight)
                    bar(height: TimelineView.zoomLaneHeight)
                    bar(height: TimelineView.audioLaneHeight)
                    bar(height: TimelineView.audioLaneHeight)
                }
            }
            .padding(PK.Spacing.l)

            Divider()

            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: PK.Spacing.m) {
                    bar(height: 20).frame(width: 120)
                    bar(height: 120)
                    bar(height: 80)
                    Spacer()
                }
                .padding(PK.Spacing.l)
                .frame(width: PK.Metrics.inspectorWidth)
                Divider()
                VStack(spacing: PK.Spacing.s) {
                    ForEach(0..<6, id: \.self) { _ in
                        bar(height: PK.Metrics.railItemHeight - PK.Spacing.s)
                    }
                    Spacer()
                }
                .padding(PK.Spacing.xs)
                .frame(width: PK.Metrics.railWidth)
            }
        }
        .frame(minWidth: 1000, minHeight: 600)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Opening the editor")
    }

    private func bar(height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: PK.Radius.control, style: .continuous)
            .fill(.quaternary)
            .frame(height: height)
    }
}

/// A spinner and what opening is waiting on, in the preview. Shown only
/// once the wait is noticeable, so quick opens don't flash it.
struct LoadingStatus: View {
    let model: VideoEditorModel
    @State private var isShown = false

    var body: some View {
        VStack(spacing: PK.Spacing.m) {
            ProgressView().controlSize(.large)
            Text(model.loadingStage.message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        // The preview is black in either appearance.
        .environment(\.colorScheme, .dark)
        .opacity(isShown ? 1 : 0)
        .animation(PK.Motion.standard, value: isShown)
        .task {
            try? await Task.sleep(for: .milliseconds(400))
            isShown = true
        }
    }
}
