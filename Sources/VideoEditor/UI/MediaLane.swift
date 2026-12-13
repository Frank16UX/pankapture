import AppCore
import AppKit
import DesignSystem
import SwiftUI

/// A lane of imported clips on the timeline (PRD MD-2): Screen and Full
/// Frame clips share one, camera clips have another. Drag a clip to move
/// it, ⌥-drag to slip which part of the movie plays, drag an end to trim.
struct MediaLane: View {
    @Bindable var model: VideoEditorModel
    let scale: TimelineScale
    let lane: MediaClip.Lane

    /// The clip as it was when a drag began, and whether it slips.
    @State private var dragStart: MediaClip?
    @State private var isSlipping = false
    @State private var hoveredID: MediaClip.ID?

    private var height: CGFloat { TimelineView.mediaLaneHeight }

    var body: some View {
        let clips = model.project.clips(in: lane)
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: PK.Radius.control, style: .continuous)
                .fill(.quaternary.opacity(0.6))
                .frame(width: scale.usableWidth, height: height)
                .offset(x: scale.inset)
                .overlay(alignment: .leading) {
                    if clips.isEmpty {
                        Label(lane == .main ? "Media — place items from the Media pane, or drop files here" : "Camera clips",
                              systemImage: "photo.on.rectangle.angled")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, scale.inset + PK.Spacing.s)
                            .allowsHitTesting(false)
                    }
                }
                .onTapGesture { model.selectedClipID = nil }

            ForEach(clips.filter { scale.isVisible($0.range) }) { clip in
                block(clip)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .mask(alignment: .topLeading) { LaneMask(scale: scale) }
        // Files dropped here become this lane's clips (MD-2); the timeline's
        // own drop, elsewhere, places Screen clips.
        .dropDestination(for: URL.self) { urls, location in
            model.importMedia(urls, placeAt: scale.time(location.x), role: lane == .camera ? .camera : .screen)
            return true
        }
        .accessibilityLabel(lane == .main ? "Media clips" : "Camera clips")
    }

    private func tint(_ role: MediaClip.Role) -> Color {
        switch role {
        case .screen: .indigo
        case .fullFrame: .orange
        case .camera: .teal
        }
    }

    private func block(_ clip: MediaClip) -> some View {
        let isSelected = model.selectedClipID == clip.id
        let isActive = isSelected || hoveredID == clip.id
        let shown = scale.block(clip.range, minimumWidth: EdgeHandle.width * 2)
        let color = tint(clip.role)
        let name = model.project.mediaItem(clip.mediaID)?.name ?? "Missing"
        return RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(color.opacity(isSelected ? 0.95 : 0.6))
            .strokeBorder(isSelected ? Color.white : .clear, lineWidth: 2)
            .overlay(alignment: .leading) {
                if shown.visibleWidth > 56 {
                    HStack(spacing: PK.Spacing.xxs) {
                        Label(name, systemImage: clip.role.symbol)
                        if clip.syncConfidence != nil {
                            Image(systemName: "waveform.badge.checkmark")
                                .accessibilityLabel("Synced by sound")
                        }
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.leading, shown.hidden + EdgeHandle.width + PK.Spacing.xxs)
                    .allowsHitTesting(false)
                }
            }
            .shadow(color: isSelected ? color.opacity(0.6) : .clear, radius: 4)
            .frame(width: shown.width, height: height - 4)
            .overlay(alignment: .leading) {
                if isActive, shown.showsStart { edgeHandle(clip, isStart: true) }
            }
            .overlay(alignment: .trailing) {
                if isActive, shown.showsEnd { edgeHandle(clip, isStart: false) }
            }
            .contentShape(Rectangle())
            .offset(x: shown.x, y: 2)
            .onHover { hovering in
                if hovering { hoveredID = clip.id } else if hoveredID == clip.id { hoveredID = nil }
            }
            .gesture(moveGesture(clip))
            .simultaneousGesture(TapGesture().onEnded { select(clip) })
            .help("Drag to move, ⌥-drag to choose which part plays, drag the ends to trim. ⌥← ⌥→ nudge by a frame; ⌫ removes it.")
            .accessibilityElement()
            .accessibilityLabel("\(clip.role.title) clip \(name) from \(Format.time(clip.range.start)) to \(Format.time(clip.range.end))")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { select(clip) }
            .accessibilityAction(named: "Nudge Earlier") {
                select(clip)
                model.nudgeSelectedClip(frames: -1)
            }
            .accessibilityAction(named: "Nudge Later") {
                select(clip)
                model.nudgeSelectedClip(frames: 1)
            }
            .accessibilityAction(named: "Remove") {
                select(clip)
                model.deleteSelected()
            }
    }

    private func select(_ clip: MediaClip) {
        model.selectClip(clip.id)
        if !clip.range.contains(model.playhead) { model.seek(toSource: clip.range.start) }
    }

    private func edgeHandle(_ clip: MediaClip, isStart: Bool) -> some View {
        EdgeHandle(isStart: isStart)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .named(TimelineView.space))
                    .onChanged { value in
                        if dragStart == nil {
                            dragStart = clip
                            model.selectClip(clip.id)
                            model.beginContinuousEdit()
                        }
                        guard let start = dragStart else { return }
                        // Relative to where the edge was grabbed (no jump on click).
                        let edge = isStart ? start.range.start : start.range.end
                        let time = scale.time(scale.x(edge) + value.translation.width)
                        model.edit { project in
                            if isStart { project.setClipStart(id: start.id, to: time) } else { project.setClipEnd(id: start.id, to: time) }
                        }
                    }
                    .onEnded { _ in
                        dragStart = nil
                        model.endContinuousEdit()
                    }
            )
            .accessibilityLabel(isStart ? "Clip start" : "Clip end")
    }

    /// Moves the clip, or with ⌥ held when the drag starts, slips it.
    private func moveGesture(_ clip: MediaClip) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                if dragStart == nil {
                    dragStart = clip
                    isSlipping = NSEvent.modifierFlags.contains(.option)
                    model.selectClip(clip.id)
                    model.beginContinuousEdit()
                }
                guard let start = dragStart else { return }
                let delta = scale.seconds(value.translation.width)
                let slipping = isSlipping
                model.edit { project in
                    guard let current = project.clip(start.id) else { return }
                    if slipping {
                        // Dragging right shows earlier media at the same place.
                        let target = start.offset - delta * start.rate
                        project.slipClip(id: start.id, by: target - current.offset)
                    } else {
                        project.moveClip(id: start.id, by: start.range.start + delta - current.range.start)
                    }
                }
            }
            .onEnded { _ in
                dragStart = nil
                isSlipping = false
                model.endContinuousEdit()
            }
    }
}
