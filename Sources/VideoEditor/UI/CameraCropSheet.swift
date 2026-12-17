import DesignSystem
import SwiftUI

/// Crops the webcam picture (PRD CAM-9): the whole camera frame at the
/// playhead with the part that shows marked out in the layer's shape. Drag
/// inside to move it, a corner to resize it (it keeps the shape's aspect),
/// or center it on the face. Nothing changes until Confirm, one undo step.
struct CameraCropSheet: View {
    @Bindable var model: VideoEditorModel
    @Environment(\.dismiss) private var dismiss

    @State private var picture: CGImage?
    @State private var isLoading = true
    /// The part shown, normalized to the picture **as shown** (flipped when
    /// the camera is mirrored), top-left origin. `nil` until it's known.
    @State private var shown: CGRect?
    /// Reset was the last change: store no crop, so the layer keeps showing
    /// the middle whatever its shape.
    @State private var isReset = false
    @State private var isChanged = false
    @State private var dragStart: CGRect?

    private var camera: CameraOverlay { model.project.camera ?? .standard }
    /// The upright, unmirrored size of the webcam picture.
    private var frame: CGSize { model.media?.camera?.size ?? CGSize(width: 16, height: 9) }
    private var aspect: CGFloat { CGFloat(camera.shape.aspect) }
    /// Normalized height of a crop per normalized width, for the shape's aspect.
    private var heightPerWidth: CGFloat { frame.width / max(1, aspect * frame.height) }

    var body: some View {
        VStack(alignment: .leading, spacing: PK.Spacing.l) {
            Text("Crop Camera")
                .font(.headline)
            canvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            details
            HStack {
                Button("Reset", systemImage: "arrow.counterclockwise", action: reset)
                    .disabled(shown == nil)
                Button("Center on Face", systemImage: "person.crop.square") {
                    Task { await centerOnFace() }
                }
                .disabled(shown == nil || model.isFindingFace)
                if model.isFindingFace {
                    ProgressView().controlSize(.small)
                } else if let message = model.faceMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Discard Changes", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Confirm Changes", action: confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(shown == nil)
            }
        }
        .padding(PK.Spacing.xl)
        .frame(width: PK.Metrics.cropSheetSize.width, height: PK.Metrics.cropSheetSize.height)
        .task { await load() }
        .onAppear { model.faceMessage = nil }
    }

    // MARK: Canvas

    @ViewBuilder private var canvas: some View {
        if let picture, let shown {
            GeometryReader { geometry in
                let fit = CanvasLayout.aspectFit(frame, in: CGRect(origin: .zero, size: geometry.size))
                let rect = CGRect(x: fit.minX + shown.minX * fit.width, y: fit.minY + shown.minY * fit.height,
                                  width: shown.width * fit.width, height: shown.height * fit.height)
                let radius = camera.cornerRadius(for: rect.size)
                ZStack(alignment: .topLeading) {
                    Image(decorative: picture, scale: 1)
                        .resizable()
                        .scaleEffect(x: camera.isMirrored ? -1 : 1, y: 1)
                        .frame(width: fit.width, height: fit.height)
                        .offset(x: fit.minX, y: fit.minY)
                        .accessibilityHidden(true)
                    // Overlay chrome over arbitrary video: fixed overlay tokens (DESIGN §2).
                    Path { path in
                        path.addRect(fit)
                        path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius))
                    }
                    .fill(Color.black.opacity(PK.Overlay.dimOpacity), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)
                    RoundedRectangle(cornerRadius: radius)
                        .strokeBorder(PK.Overlay.selectionStroke.opacity(0.9), lineWidth: 1.5)
                        .background(Rectangle().strokeBorder(PK.Overlay.selectionStroke.opacity(0.35), lineWidth: PK.Metrics.hairline))
                        .contentShape(Rectangle())
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .pointerStyle(.grabActive)
                        .gesture(moveGesture(fit: fit))
                        .help("Drag to move the crop")
                        .accessibilityElement()
                        .accessibilityLabel("Camera crop")
                        .accessibilityHint("Drag to move. Use the corners to resize.")
                    ForEach(Corner.allCases) { corner in
                        handle(corner, at: corner.point(of: rect), fit: fit)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: PK.Radius.thumbnail, style: .continuous))
        } else if isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("Can't Show the Camera", systemImage: "web.camera",
                                   description: Text("The camera's picture couldn't be read from the recording."))
        }
    }

    private func handle(_ corner: Corner, at point: CGPoint, fit: CGRect) -> some View {
        Circle()
            .fill(PK.Overlay.selectionStroke)
            .overlay(Circle().strokeBorder(Color.black.opacity(0.4), lineWidth: PK.Metrics.hairline))
            .frame(width: PK.Overlay.handleSize + 5, height: PK.Overlay.handleSize + 5)
            .contentShape(Circle().inset(by: -6))
            .position(point)
            .pointerStyle(.frameResize(position: corner.position))
            .gesture(resizeGesture(corner, fit: fit))
            .help("Drag to resize the crop")
            .accessibilityLabel("Crop corner")
    }

    @ViewBuilder private var details: some View {
        if let shown {
            let size = CGSize(width: shown.width * frame.width, height: shown.height * frame.height)
            HStack(spacing: PK.Spacing.xl) {
                LabeledContent("Size", value: "\(Int(size.width.rounded())) × \(Int(size.height.rounded()))")
                LabeledContent("Position", value: "\(Int((shown.minX * frame.width).rounded())), \(Int((shown.minY * frame.height).rounded()))")
                LabeledContent("Shape", value: camera.shape.title)
            }
            .font(.callout)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
    }

    // MARK: Gestures

    private func moveGesture(fit: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard let current = shown else { return }
                let start = dragStart ?? current
                dragStart = start
                let x = (start.minX + value.translation.width / fit.width).clamped(to: 0...max(0, 1 - start.width))
                let y = (start.minY + value.translation.height / fit.height).clamped(to: 0...max(0, 1 - start.height))
                update(CGRect(x: x, y: y, width: start.width, height: start.height))
            }
            .onEnded { _ in dragStart = nil }
    }

    private func resizeGesture(_ corner: Corner, fit: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard let current = shown else { return }
                let start = dragStart ?? current
                dragStart = start
                let translation = CGSize(width: value.translation.width / fit.width, height: value.translation.height / fit.height)
                update(Self.resized(start, from: corner, by: translation, heightPerWidth: heightPerWidth,
                                    minimumWidth: minimumWidth))
            }
            .onEnded { _ in dragStart = nil }
    }

    /// The smallest crop's normalized width.
    private var minimumWidth: CGFloat {
        CameraFraming.minimumSize * min(frame.width, frame.height) / max(1, frame.width)
    }

    /// `start` resized by dragging `corner` by `translation` (normalized),
    /// about the opposite corner, keeping its aspect and inside the picture.
    static func resized(_ start: CGRect, from corner: Corner, by translation: CGSize, heightPerWidth: CGFloat,
                        minimumWidth: CGFloat) -> CGRect {
        let anchor = corner.opposite.point(of: start)
        let moved = corner.point(of: start)
        let pointer = CGPoint(x: moved.x + translation.width, y: moved.y + translation.height)
        let room = CGSize(width: corner.isLeading ? anchor.x : 1 - anchor.x,
                          height: corner.isTop ? anchor.y : 1 - anchor.y)
        var width = max(abs(pointer.x - anchor.x), abs(pointer.y - anchor.y) / heightPerWidth)
        width = min(width, room.width, room.height / heightPerWidth)
        width = max(width, min(minimumWidth, room.width, room.height / heightPerWidth))
        let height = width * heightPerWidth
        return CGRect(x: corner.isLeading ? anchor.x - width : anchor.x,
                      y: corner.isTop ? anchor.y - height : anchor.y,
                      width: width, height: height)
    }

    // MARK: Actions

    private func update(_ rect: CGRect) {
        shown = rect
        isReset = false
        isChanged = true
    }

    private func load() async {
        isLoading = true
        picture = await model.cameraPicture(width: 1280)
        isLoading = false
        guard picture != nil else { return }
        shown = normalized(CameraFraming.region(crop: camera.crop, in: frame, aspect: aspect, mirrored: camera.isMirrored))
    }

    private func reset() {
        shown = normalized(CameraFraming.region(crop: nil, in: frame, aspect: aspect, mirrored: camera.isMirrored))
        isReset = true
        isChanged = true
    }

    private func centerOnFace() async {
        guard let crop = await model.faceCrop() else { return }
        update(normalized(CameraFraming.region(crop: crop, in: frame, aspect: aspect, mirrored: camera.isMirrored)))
    }

    private func confirm() {
        if isChanged, let shown {
            let pixels = CGRect(x: shown.minX * frame.width, y: shown.minY * frame.height,
                                width: shown.width * frame.width, height: shown.height * frame.height)
            model.setCameraCrop(isReset ? nil : CameraFraming.crop(fromRegion: pixels, in: frame, mirrored: camera.isMirrored))
        }
        dismiss()
    }

    /// A region in pixels of the picture, normalized.
    private func normalized(_ region: CGRect) -> CGRect {
        CGRect(x: region.minX / frame.width, y: region.minY / frame.height,
               width: region.width / frame.width, height: region.height / frame.height)
    }

    // MARK: Corners

    enum Corner: CaseIterable, Identifiable {
        case topLeading, topTrailing, bottomLeading, bottomTrailing

        var id: Self { self }
        var isTop: Bool { self == .topLeading || self == .topTrailing }
        var isLeading: Bool { self == .topLeading || self == .bottomLeading }

        var opposite: Corner {
            switch self {
            case .topLeading: .bottomTrailing
            case .topTrailing: .bottomLeading
            case .bottomLeading: .topTrailing
            case .bottomTrailing: .topLeading
            }
        }

        var position: FrameResizePosition {
            switch self {
            case .topLeading: .topLeading
            case .topTrailing: .topTrailing
            case .bottomLeading: .bottomLeading
            case .bottomTrailing: .bottomTrailing
            }
        }

        func point(of rect: CGRect) -> CGPoint {
            CGPoint(x: isLeading ? rect.minX : rect.maxX, y: isTop ? rect.minY : rect.maxY)
        }
    }
}
