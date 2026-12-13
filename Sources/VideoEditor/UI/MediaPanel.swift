import AppCore
import DesignSystem
import SwiftUI

/// The inspector's Media pane (PRD §5.14): what's imported, and the selected
/// clip's settings.
struct MediaSection: View {
    @Bindable var model: VideoEditorModel

    var body: some View {
        if let clip = model.selectedClip, let item = model.selectedClipItem {
            SelectedClipSection(model: model, clip: clip, item: item)
        }
        Section("Imported") {
            if model.project.media.isEmpty {
                Text("Import movies, pictures or GIFs (⌘I), or drop them on the timeline. A clip covers the screen, the whole frame or the camera.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.project.media) { item in
                MediaRow(model: model, item: item)
            }
            HStack {
                Button("Import Media…", systemImage: "plus", action: model.showImportPanel)
                    .help("Import Media — ⌘I")
                if model.importingMediaCount > 0 {
                    ProgressView().controlSize(.small)
                    Text("Importing…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let error = model.mediaImportError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// One imported item: what it is, and adding it at the playhead.
private struct MediaRow: View {
    @Bindable var model: VideoEditorModel
    let item: MediaItem

    var body: some View {
        HStack(spacing: PK.Spacing.s) {
            MediaThumbnail(url: item.url, isVideo: item.isMovie)
                .frame(width: 48, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: PK.Radius.control, style: .continuous))
            VStack(alignment: .leading, spacing: PK.Spacing.xxs) {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(details)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Menu {
                ForEach(MediaClip.Role.allCases) { role in
                    Button("Add as \(role.title) Clip", systemImage: role.symbol) { model.addClipAtPlayhead(item, role: role) }
                }
                Divider()
                Button("Remove from Recording", systemImage: "trash", role: .destructive) { model.removeMedia(item.id) }
            } label: {
                Image(systemName: "plus.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Add at the playhead")
            .accessibilityLabel("Add \(item.name)")
        }
        .accessibilityElement(children: .combine)
    }

    private var details: String {
        let size = "\(Int(item.size.width))×\(Int(item.size.height))"
        if item.wasGIF { return "GIF · \(Format.time(item.duration)) · \(size)" }
        guard item.isMovie else { return "Picture · \(size)" }
        return "Movie · \(Format.time(item.duration)) · \(size)" + (item.hasAudio ? " · sound" : "")
    }
}

/// The selected clip's settings (MD-3–MD-6, MD-8).
private struct SelectedClipSection: View {
    @Bindable var model: VideoEditorModel
    let clip: MediaClip
    let item: MediaItem

    var body: some View {
        Section("Selected Clip") {
            LabeledContent("Item") {
                Text(item.name).lineLimit(1).truncationMode(.middle)
            }
            Picker("Covers", selection: binding(\.role)) {
                ForEach(MediaClip.Role.allCases) { role in
                    Label(role.title, systemImage: role.symbol).tag(role)
                }
            }
            if clip.role == .camera {
                Picker("Shows", selection: binding(\.cameraScope)) {
                    ForEach(MediaClip.CameraScope.allCases) { Text($0.title).tag($0) }
                }
                .help("Everywhere the camera shows, or only where it fills the frame (Camera Only)")
                if item.isMovie {
                    Button("Cover the Whole Recording", systemImage: "arrow.left.and.right", action: model.extendSelectedClip)
                        .help("Make the clip as long as the movie allows")
                }
            } else {
                // A camera clip keeps the camera's shape, so it has no Fit (MD-3).
                FittingSegmentedPicker("Shape", selection: binding(\.fit)) {
                    ForEach(MediaClip.Fit.allCases) { Text($0.title).tag($0) }
                }
            }
            // Every clip can crossfade: a camera clip dissolves over the webcam.
            LabeledContent("Crossfade") {
                HStack {
                    Slider(value: binding(\.crossfade), in: 0...MediaClip.maximumCrossfade, step: 0.05)
                    Text(String(format: "%.2fs", clip.crossfade))
                        .font(.caption.monospacedDigit())
                        .frame(width: PK.Metrics.sliderValueWidth, alignment: .trailing)
                }
            }
            if !item.isMovie {
                Toggle("Push In", isOn: binding(\.pushIn))
                    .help("The picture slowly moves closer while it shows")
            }
            if item.isMovie, item.hasAudio {
                Picker("Sound", selection: binding(\.sound)) {
                    ForEach(MediaClip.Sound.allCases) { Text($0.title).tag($0) }
                }
                .help("Muted keeps the microphone; the clip's sound can replace it for the clip")
            }
        }
        if item.isMovie {
            Section("Timing") {
                LabeledContent("Plays from") {
                    HStack(spacing: PK.Spacing.xs) {
                        Text(Format.time(clip.offset))
                            .font(.callout.monospacedDigit())
                        Button("Earlier", systemImage: "chevron.left") { model.nudgeSelectedClip(frames: -1) }
                            .help("Move the clip's content a frame earlier — ⌥←")
                        Button("Later", systemImage: "chevron.right") { model.nudgeSelectedClip(frames: 1) }
                            .help("Move the clip's content a frame later — ⌥→")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                }
                if item.hasAudio {
                    HStack {
                        Button("Sync to Recording", systemImage: "waveform.path", action: model.syncSelectedClip)
                            .disabled(!model.canSyncSelectedClip)
                            .help("Line the clip up with the recording by matching their sound")
                        if model.syncingClipID == clip.id {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if let message = model.syncMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let confidence = clip.syncConfidence {
                        Label("Synced by sound, \(VideoEditorModel.confidenceText(confidence))", systemImage: "waveform.badge.checkmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        Section {
            HStack {
                Button("Split at Playhead", systemImage: "scissors") { model.splitSelectedClipAtPlayhead() }
                    .disabled(!clip.range.contains(model.playhead))
                Spacer()
                Button("Delete Clip", systemImage: "trash", role: .destructive, action: model.deleteSelected)
            }
            .buttonStyle(.borderless)
        }
    }

    /// A binding to one of the clip's settings, applied as an undoable edit.
    private func binding<Value>(_ keyPath: WritableKeyPath<MediaClip, Value>) -> Binding<Value> {
        Binding(
            get: { clip[keyPath: keyPath] },
            set: { value in model.updateSelectedClip { $0[keyPath: keyPath] = value } }
        )
    }
}
