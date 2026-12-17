import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO

/// Everything needed to draw one output frame, resolved from a project for a
/// specific output size. Immutable and `Sendable`: it travels inside the
/// compositor instruction to AVFoundation's render queue.
public struct RenderPlan: Sendable, Equatable {
    /// Display-oriented source frame size, pixels.
    public var sourceSize: CGSize
    /// Rotation that turns the decoded buffer upright (from `preferredTransform`).
    public var orientation: CGImagePropertyOrientation
    /// Output frame size, pixels.
    public var renderSize: CGSize
    /// Where the video sits in the output (pixels; centered, so origin-agnostic).
    public var videoRect: CGRect
    /// Rounded-corner radius of the video, pixels.
    public var cornerRadius: CGFloat
    public var shadow: Bool
    public var fill: VideoBackground.Fill
    /// Rotation that turns background-video frames upright.
    public var backgroundOrientation: CGImagePropertyOrientation
    /// The zooms with their animation settings and follow paths (ZM-3, ZM-4).
    public var zoomTrack: ZoomTrack
    public var zooms: [ZoomSegment] { zoomTrack.zooms }
    /// Zoom moves a camera over the whole canvas (see `VideoEditProject.zoomFillsFrame`).
    public var zoomFillsFrame: Bool
    /// The webcam layer to draw (shown somewhere, and the source has a
    /// camera track).
    public var camera: CameraOverlay?
    /// Where the camera fills the frame or is hidden (PRD CAM-6).
    public var cameraLayouts: [CameraLayoutSegment]
    /// Rotation that turns camera frames upright.
    public var cameraOrientation: CGImagePropertyOrientation
    /// How finely the camera background is separated (PRD CAM-1).
    public var cameraMatteQuality: CameraMatte.Quality
    public var timeline: Timeline
    /// Burned-in captions (PRD CAP-3), when on and there's a transcript.
    public var captions: CaptionTrack?
    /// The editor turns zoom off while the user positions a zoom rectangle.
    public var zoomEnabled: Bool
    public var altersFrame: Bool
    /// Imported clips with what's needed to draw them (ADR-50).
    public var clips: [RenderClip]

    /// - Parameters:
    ///   - shortSideCap: resolution cap, never upscaling (the preview, MP4
    ///     sharing exports); applied after `shortSide` or `scale`.
    ///   - shortSide: exact shorter side, up or down (MP4 resolution presets).
    ///   - scale: fraction of the canvas (MP4 percentage presets); ignored
    ///     when `shortSide` is set.
    ///   - width: exact output width cap (GIF).
    public init(
        project: VideoEditProject,
        sourceSize: CGSize,
        orientation: CGImagePropertyOrientation = .up,
        shortSideCap: Double? = nil,
        shortSide: Double? = nil,
        scale: Double? = nil,
        width: Int? = nil,
        zoomEnabled: Bool = true,
        backgroundOrientation: CGImagePropertyOrientation = .up,
        hasCameraTrack: Bool = false,
        cameraOrientation: CGImagePropertyOrientation = .up,
        cameraMatteQuality: CameraMatte.Quality = .balanced,
        zoomPaths: ZoomPaths = [:]
    ) {
        let background = project.background
        let canvas = CanvasLayout.canvasSize(source: sourceSize, aspect: background.aspect)
        var renderSize = shortSide != nil
            ? CanvasLayout.scaled(canvas, shortSide: shortSide)
            : CanvasLayout.scaled(canvas, scale: scale)
        renderSize = CanvasLayout.scaled(renderSize, shortSideCap: shortSideCap)
        if width != nil { renderSize = CanvasLayout.scaled(renderSize, width: width) }
        let videoRect = CanvasLayout.videoRect(canvas: renderSize, source: sourceSize, padding: background.effectivePadding)

        self.sourceSize = sourceSize
        self.orientation = orientation
        self.renderSize = renderSize
        self.videoRect = videoRect
        self.cornerRadius = CGFloat(background.effectiveCornerRadius) * min(videoRect.width, videoRect.height)
        self.shadow = background.effectiveShadow
        self.fill = background.fill
        self.backgroundOrientation = backgroundOrientation
        self.zoomTrack = ZoomTrack(zooms: project.zooms, settings: project.zoomSettings, paths: zoomPaths)
        self.zoomFillsFrame = project.zoomFillsFrame
        // An imported camera clip draws the camera layer even without a webcam (MD-4).
        let camera = hasCameraTrack || project.hasCameraClips ? (project.camera ?? .standard) : nil
        self.camera = camera.flatMap { CameraLayoutMath.showsCamera(segments: project.cameraLayouts, isVisible: $0.isVisible) ? $0 : nil }
        self.cameraLayouts = project.cameraLayouts
        self.cameraOrientation = cameraOrientation
        self.cameraMatteQuality = cameraMatteQuality
        self.timeline = Timeline(project: project)
        self.captions = project.captionTrack(timeline: self.timeline, portrait: renderSize.height > renderSize.width)
        self.zoomEnabled = zoomEnabled
        self.altersFrame = background.altersFrame
        self.clips = project.clips.compactMap { clip in
            project.mediaItem(clip.mediaID).map { RenderClip(clip: clip, item: $0) }
        }
    }

    /// When false, frames are a plain scaled copy of the source and the much
    /// cheaper built-in compositor is used instead of `VideoEditCompositor`.
    public var needsCustomCompositor: Bool {
        altersFrame || camera != nil || captions != nil || (zoomEnabled && !zoomTrack.isEmpty) || !clips.isEmpty
    }

    /// The clip of each lane showing at source `time` (lanes never overlap).
    public func activeClips(at time: Double) -> [RenderClip] {
        clips.filter { time >= $0.clip.range.start && time < $0.clip.range.end }
    }

    /// Where the camera layer usually sits in the output, pixels,
    /// **bottom-left** origin (Core Image), before any full-frame zoom or
    /// camera layout.
    public var cameraRect: CGRect? {
        guard let camera else { return nil }
        // `videoRect` is centered, so it's the same in both origins.
        let topLeft = camera.frame(video: videoRect, canvas: CGRect(origin: .zero, size: renderSize))
        return CGRect(x: topLeft.minX, y: renderSize.height - topLeft.maxY, width: topLeft.width, height: topLeft.height)
    }

    /// Identity of the static backdrop (fill + shadow) so it can be cached.
    var backdropKey: BackdropKey {
        BackdropKey(
            geometry: [renderSize.width, renderSize.height, videoRect.minX, videoRect.minY,
                       videoRect.width, videoRect.height, cornerRadius].map(Double.init),
            shadow: shadow,
            fill: fill
        )
    }

    struct BackdropKey: Hashable, Sendable {
        var geometry: [Double]
        var shadow: Bool
        var fill: VideoBackground.Fill
    }
}

/// An imported clip as the renderer needs it: placement plus its media's
/// shape and orientation.
public struct RenderClip: Sendable, Equatable {
    public var clip: MediaClip
    /// Upright size, pixels.
    public var size: CGSize
    /// Rotation that turns a movie's frames upright (pictures are decoded upright).
    public var orientation: CGImagePropertyOrientation
    /// The picture's file; `nil` for a movie, whose frames come from its lane's track.
    public var pictureURL: URL?
    /// Has transparency (a GIF): drawn over what's beneath, without bars.
    public var isOverlay: Bool

    public init(clip: MediaClip, item: MediaItem) {
        self.clip = clip
        self.size = item.size
        self.orientation = item.isMovie ? item.orientation : .up
        self.pictureURL = item.isMovie ? nil : item.url
        self.isOverlay = item.wasGIF
    }
}

/// A clip's picture for one output frame.
public struct ClipFrame {
    public var clip: RenderClip
    public var image: CIImage

    public init(clip: RenderClip, image: CIImage) {
        self.clip = clip
        self.image = image
    }
}

/// Draws output frames with Core Image: the video placed on its background
/// with rounded corners and a shadow, zoomed either inside the video or (full
/// frame) as a camera over the whole canvas. Pure function of the plan, time,
/// and source images; `VideoEditCompositor` supplies the GPU context.
public struct FrameRenderer: Sendable {
    public let plan: RenderPlan

    public init(plan: RenderPlan) {
        self.plan = plan
    }

    public var canvasRect: CGRect { CGRect(origin: .zero, size: plan.renderSize) }

    /// The static part behind the video: fill and shadow. Cache it per plan
    /// (`VideoEditCompositor` renders it once into a bitmap). With a video
    /// fill it's only the shadow, over transparency; each frame's background
    /// picture goes underneath (`render(…, background:)`).
    public func makeBackdrop() -> CIImage {
        let canvas = canvasRect
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: canvas)
        var backdrop: CIImage
        switch plan.fill {
        case .none:
            backdrop = black
        case let .solid(color):
            backdrop = CIImage(color: CIColor(cgColor: color.cgColor)).cropped(to: canvas)
        case .gradient, .customGradient:
            backdrop = plan.fill.gradient.map { gradientImage($0, in: canvas) } ?? black
        case let .image(url):
            let picture = CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
            backdrop = picture.map { aspectFill($0, in: canvas) } ?? black
        case .video:
            backdrop = CIImage(color: .clear).cropped(to: canvas)
        }

        if plan.shadow {
            backdrop = shadowImage().composited(over: backdrop).cropped(to: canvas)
        }
        return backdrop
    }

    /// Composes the output frame at output `time` (seconds). `background` is
    /// the background video's frame when the fill is a video; `camera` the
    /// webcam track's frame. `matteSmoother` steadies the camera person's
    /// outline over the frames it has seen (the compositor's own).
    public func render(
        source: CIImage,
        outputTime time: Double,
        backdrop: CIImage? = nil,
        background: CIImage? = nil,
        camera cameraFrame: CIImage? = nil,
        clips: [ClipFrame] = [],
        caption: CIImage? = nil,
        matteSmoother: MatteSmoother? = nil
    ) -> CIImage {
        let upright = source.oriented(plan.orientation)
        var frame = upright.transformed(by: CGAffineTransform(translationX: -upright.extent.minX, y: -upright.extent.minY))
        let size = frame.extent.size
        let canvas = canvasRect

        let sourceTime = plan.timeline.sourceTime(forOutput: time)
        // A Screen clip takes the recording's place before zooms, corners
        // and shadow apply to it (MD-3).
        if let screen = clips.first(where: { $0.clip.clip.role == .screen }) {
            frame = clipImage(screen, in: CGRect(origin: .zero, size: size), at: sourceTime, over: frame)
        }
        // Full-frame zoom moves a camera over the canvas; otherwise the zoom
        // crops the source inside the (fixed) video rect.
        var camera = CGAffineTransform.identity
        var visible = ZoomMath.fullFrame
        if plan.zoomEnabled {
            if plan.zoomFillsFrame {
                if let shown = plan.zoomTrack.canvasVisibleRect(at: sourceTime, canvas: plan.renderSize, videoRect: plan.videoRect),
                   shown.width > 0 {
                    let scale = canvas.width / shown.width
                    camera = CGAffineTransform(translationX: -shown.minX, y: -shown.minY)
                        .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                }
            } else {
                visible = plan.zoomTrack.transform(at: sourceTime).visibleRect
            }
        }

        // Visible rect: normalized top-left → Core Image pixels (bottom-left).
        let crop = CGRect(
            x: visible.minX * size.width,
            y: (1 - visible.maxY) * size.height,
            width: max(1, visible.width * size.width),
            height: max(1, visible.height * size.height)
        )
        let target = plan.videoRect.applying(camera)
        let radius = plan.cornerRadius * abs(camera.a)
        let transform = CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
            .concatenating(CGAffineTransform(scaleX: target.width / crop.width, y: target.height / crop.height))
            .concatenating(CGAffineTransform(translationX: target.minX, y: target.minY))
        var video = frame.clampedToExtent().transformed(by: transform).cropped(to: target)

        if radius > 0.5 {
            let mask = roundedRect(target, radius: radius, color: CIColor(red: 1, green: 1, blue: 1))
            let blend = CIFilter.blendWithAlphaMask()
            blend.inputImage = video
            blend.backgroundImage = CIImage.empty()
            blend.maskImage = mask
            video = blend.outputImage ?? video
        }

        var frameImage: CIImage
        if plan.altersFrame || camera != .identity {
            var back = backdrop ?? makeBackdrop()
            if let background, plan.fill.videoURL != nil {
                back = back.composited(over: aspectFill(background.oriented(plan.backgroundOrientation), in: canvas))
            }
            if camera != .identity {
                back = back.transformed(by: camera)
            }
            frameImage = video.composited(over: back.cropped(to: canvas))
        } else {
            frameImage = video
        }
        // The webcam stays put while the video zooms; a full-frame zoom
        // moves it along with everything else.
        let cameraClip = clips.first { $0.clip.clip.role == .camera }
        if cameraFrame != nil || cameraClip != nil,
           let layer = cameraLayer(cameraFrame, clip: cameraClip, at: sourceTime, zoom: camera, smoother: matteSmoother) {
            frameImage = layer.composited(over: frameImage)
        }
        // A Full Frame clip covers everything but the captions (MD-3).
        if let full = clips.first(where: { $0.clip.clip.role == .fullFrame }) {
            frameImage = clipImage(full, in: canvas, at: sourceTime, over: frameImage.cropped(to: canvas))
        }
        // Captions sit on the canvas, unaffected by zooms.
        if let caption { frameImage = caption.composited(over: frameImage) }
        return frameImage.cropped(to: canvas)
    }

    /// The webcam frame cropped to the layer's shape, with a soft shadow,
    /// at source `time`: at `plan.cameraRect` (moved by `zoom`, a full-frame
    /// zoom's camera), or on its way to filling the canvas or hiding (CAM-6).
    ///
    /// An imported camera clip (MD-4) takes the webcam's place, everywhere
    /// or only while the camera fills the frame, dissolving at its ends.
    func cameraLayer(_ frame: CIImage?, clip: ClipFrame? = nil, at time: Double = 0, zoom: CGAffineTransform = .identity,
                     smoother: MatteSmoother? = nil) -> CIImage? {
        guard let overlay = plan.camera, let usual = plan.cameraRect?.applying(zoom), usual.width > 1, usual.height > 1 else { return nil }
        let state = CameraLayoutMath.state(at: time, segments: plan.cameraLayouts, isVisible: overlay.isVisible)
        guard state.visibility > 0.001 else { return nil }
        let fullness = CGFloat(state.fullness)
        let canvas = canvasRect
        let rect = CGRect(
            x: usual.minX + (canvas.minX - usual.minX) * fullness,
            y: usual.minY + (canvas.minY - usual.minY) * fullness,
            width: usual.width + (canvas.width - usual.width) * fullness,
            height: usual.height + (canvas.height - usual.height) * fullness
        )

        // The picture going into the layer, upright (and the webcam mirrored).
        let webcam = frame.map { webcamUpright($0, mirrored: overlay.isMirrored) }
        var input = webcam
        // The webcam is cut to the layer's crop (CAM-9); a clip, or a blend
        // already cut, is only center-cropped.
        var crop = overlay.crop
        var visibility = state.visibility
        if let clip {
            let scope = clip.clip.clip.cameraScope == .whenFull ? state.fullness : 1
            let weight = clip.clip.clip.opacity(at: time) * scope
            let picture = upright(clip.image, orientation: clip.clip.orientation)
            if let webcam, weight < 0.999 {
                if weight > 0.001 {
                    // Both cropped to the layer's shape, as each is on its
                    // own, so the framing doesn't jump when the blend ends.
                    let base = framed(webcam, overlay: overlay, aspect: rect.width / rect.height)
                    let faded = fitted(picture, in: base.extent, fit: .fill).applyingFilter("CIColorMatrix", parameters: [
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(weight)),
                    ])
                    input = faded.composited(over: base).cropped(to: base.extent)
                    crop = nil
                }
            } else {
                input = picture
                crop = nil
                if webcam == nil { visibility *= weight }
            }
        }
        guard let input, visibility > 0.001 else { return nil }
        guard let layer = cameraLayer(input, overlay: overlay, crop: crop, in: rect,
                                      cornerRadius: overlay.cornerRadius(for: usual.size) * (1 - fullness),
                                      shadow: 1 - fullness, time: time, smoother: smoother) else { return nil }
        guard visibility < 0.999 else { return layer }
        let fade = CIFilter.colorMatrix()
        fade.inputImage = layer
        fade.aVector = CIVector(x: 0, y: 0, z: 0, w: CGFloat(visibility))
        return fade.outputImage ?? layer
    }

    /// The webcam frame upright at the origin, mirrored if the layer is.
    private func webcamUpright(_ frame: CIImage, mirrored: Bool) -> CIImage {
        let image = upright(frame, orientation: plan.cameraOrientation)
        guard mirrored else { return image }
        return image.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -image.extent.width, y: 0))
    }

    /// The part of the upright webcam picture shown in a layer of `aspect`
    /// (its crop, CAM-9), moved to the origin.
    private func framed(_ webcam: CIImage, overlay: CameraOverlay, aspect: CGFloat) -> CIImage {
        let extent = webcam.extent
        guard extent.width > 0, extent.height > 0, aspect > 0, aspect.isFinite else { return webcam }
        let region = ciRegion(CameraFraming.region(crop: overlay.crop, in: extent.size, aspect: aspect, mirrored: overlay.isMirrored),
                              height: extent.height)
            .offsetBy(dx: extent.minX, dy: extent.minY)
        return webcam.cropped(to: region).transformed(by: CGAffineTransform(translationX: -region.minX, y: -region.minY))
    }

    /// A top-left rect in a picture `height` tall, in Core Image's
    /// bottom-left space.
    private func ciRegion(_ region: CGRect, height: CGFloat) -> CGRect {
        CGRect(x: region.minX, y: height - region.maxY, width: region.width, height: region.height)
    }

    /// The camera picture (`image`, upright at the origin) filling `rect`
    /// (cut to `crop` and the layer's shape, CAM-9), masked to
    /// `cornerRadius`, over a soft shadow of strength `shadow` (0…1).
    private func cameraLayer(_ image: CIImage, overlay: CameraOverlay, crop: CGRect?, in rect: CGRect, cornerRadius radius: CGFloat,
                             shadow: CGFloat, time: Double, smoother: MatteSmoother?) -> CIImage? {
        var image = image
        // Blur, replace, or remove the background on the upright frame, so
        // a replacement picture is never turned or mirrored.
        if let processed = CameraMatte.apply(overlay.background, to: image, quality: plan.cameraMatteQuality, smoother: smoother, time: time) {
            image = processed
        }
        // Cut to the crop at the layer's aspect (the middle without one),
        // then fill the layer.
        let size = image.extent.size
        guard size.width > 0, size.height > 0 else { return nil }
        let aspect = rect.width / rect.height
        let crop = ciRegion(CameraFraming.region(crop: crop, in: size, aspect: aspect, mirrored: overlay.isMirrored), height: size.height)
        let scale = rect.width / crop.width
        let placed = image
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY)))
            .cropped(to: rect)

        let sigma = Double(rect.height) * 0.04
        let reach = CGFloat(sigma * 4)
        let padded = rect.insetBy(dx: -reach, dy: -reach)
        let offset = CGAffineTransform(translationX: 0, y: -rect.height * 0.02)

        // A removed background shows only the person, shadowed by their outline.
        guard overlay.background.drawsShape else {
            guard shadow > 0.001 else { return placed }
            let silhouette = placed.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.35 * shadow),
            ])
            let outline = silhouette
                .composited(over: CIImage(color: .clear).cropped(to: padded))
                .applyingGaussianBlur(sigma: sigma * 0.5)
                .cropped(to: padded)
                .transformed(by: offset)
            return placed.composited(over: outline)
        }

        let masked: CIImage
        if radius > 0.5 {
            let blend = CIFilter.blendWithAlphaMask()
            blend.inputImage = placed
            blend.backgroundImage = CIImage.empty()
            blend.maskImage = roundedRect(rect, radius: radius, color: CIColor(red: 1, green: 1, blue: 1))
            masked = blend.outputImage ?? placed
        } else {
            masked = placed
        }
        guard shadow > 0.001 else { return masked }

        let shadowImage = roundedRect(rect, radius: radius, color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.35 * shadow))
            .composited(over: CIImage(color: .clear).cropped(to: padded))
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: padded)
            .transformed(by: offset)
        return masked.composited(over: shadowImage)
    }

    // MARK: Clips

    /// `image` turned upright by `orientation`, with its origin at (0, 0).
    func upright(_ image: CIImage, orientation: CGImagePropertyOrientation) -> CIImage {
        let turned = orientation == .up ? image : image.oriented(orientation)
        return turned.transformed(by: CGAffineTransform(translationX: -turned.extent.minX, y: -turned.extent.minY))
    }

    /// `image` scaled to fit or fill `rect`, centered, cropped to it.
    func fitted(_ image: CIImage, in rect: CGRect, fit: MediaClip.Fit, scale extra: CGFloat = 1) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, extent.width.isFinite, extent.height.isFinite else { return image }
        let ratios = (rect.width / extent.width, rect.height / extent.height)
        let scale = (fit == .fill ? max(ratios.0, ratios.1) : min(ratios.0, ratios.1)) * extra
        let size = CGSize(width: extent.width * scale, height: extent.height * scale)
        let transform = CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
        return image.transformed(by: transform).cropped(to: rect)
    }

    /// A Screen or Full Frame clip drawn into `rect` over `base`: fitted
    /// or filled, on black unless it has its own transparency, pushed in
    /// (MD-8) and faded by its crossfade (MD-3).
    func clipImage(_ frame: ClipFrame, in rect: CGRect, at time: Double, over base: CIImage) -> CIImage {
        let clip = frame.clip.clip
        let opacity = clip.opacity(at: time)
        guard opacity > 0.001 else { return base }
        var image = fitted(upright(frame.image, orientation: frame.clip.orientation), in: rect, fit: clip.fit,
                           scale: CGFloat(clip.pushInScale(at: time)))
        if !frame.clip.isOverlay {
            image = image.composited(over: CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: rect))
        }
        if opacity < 0.999 {
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(opacity)),
            ])
        }
        return image.composited(over: base)
    }

    // MARK: Pieces

    /// The soft shadow under the video, on transparency.
    ///
    /// The shape is padded with transparent pixels before blurring. Clamping
    /// it to its extent instead smears its edge rows outward into bands that
    /// the crop then cuts off: a dark frame around the video.
    func shadowImage() -> CIImage {
        let rect = plan.videoRect
        let shortSide = min(rect.width, rect.height)
        let sigma = Double(shortSide) * 0.025
        let reach = CGFloat(sigma * 4)
        let padded = rect.insetBy(dx: -reach, dy: -reach)
        let shape = roundedRect(rect, radius: plan.cornerRadius, color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.45))
            .composited(over: CIImage(color: .clear).cropped(to: padded))
        return shape
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: padded)
            .transformed(by: CGAffineTransform(translationX: 0, y: -shortSide * 0.015))
    }

    private func gradientImage(_ gradient: CustomGradient, in canvas: CGRect) -> CIImage {
        let filter = CIFilter.linearGradient()
        let points = gradient.endpoints(in: canvas)
        filter.point0 = points.start
        filter.point1 = points.end
        filter.color0 = CIColor(cgColor: gradient.start.cgColor)
        filter.color1 = CIColor(cgColor: gradient.end.cgColor)
        return (filter.outputImage ?? CIImage.empty()).cropped(to: canvas)
    }

    /// Scales `image` to cover `rect` (cropping the overflow), centered.
    func aspectFill(_ image: CIImage, in rect: CGRect) -> CIImage {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, extent.width.isFinite, extent.height.isFinite else { return image }
        let scale = max(rect.width / extent.width, rect.height / extent.height)
        let size = CGSize(width: extent.width * scale, height: extent.height * scale)
        let transform = CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
        return image.transformed(by: transform).cropped(to: rect)
    }

    private func roundedRect(_ rect: CGRect, radius: CGFloat, color: CIColor) -> CIImage {
        let generator = CIFilter.roundedRectangleGenerator()
        generator.extent = rect
        generator.radius = Float(radius)
        generator.color = color
        return generator.outputImage ?? CIImage(color: color).cropped(to: rect)
    }
}
