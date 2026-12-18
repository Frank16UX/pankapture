import CoreGraphics
import Foundation

/// Which part of the webcam picture the camera layer shows (PRD CAM-9).
///
/// A crop is stored normalized to the **upright, unmirrored** camera
/// picture with a top-left origin, so turning Mirror on or off keeps the
/// same part of the picture. The layer's shape can have another aspect than
/// the crop (the shape changed after cropping, or the camera fills the
/// frame), so the crop is the part that must show: the layer shows the
/// smallest region of its own aspect around it, inside the picture.
public enum CameraFraming {
    /// The smallest crop, as a fraction of the picture's shorter side.
    public static let minimumSize: CGFloat = 0.1
    /// How much taller a crop centered on a face is than the face, so it
    /// takes in the head and shoulders.
    public static let faceScale: CGFloat = 2.6
    /// How far below the face's center the crop's center sits, as a
    /// fraction of the crop's height: a little headroom, more shoulders.
    public static let faceDrop: CGFloat = 0.12

    /// The region of a `frame`-sized picture (pixels, top-left origin) shown
    /// in a layer of `aspect` (width ÷ height). `crop` is normalized to the
    /// unmirrored picture; `mirrored` says the picture being cut is flipped.
    /// Without a crop it's the middle of the picture, as tall or as wide as
    /// it can be.
    public static func region(crop: CGRect?, in frame: CGSize, aspect: CGFloat, mirrored: Bool) -> CGRect {
        guard frame.width > 0, frame.height > 0, aspect > 0, aspect.isFinite else {
            return CGRect(origin: .zero, size: frame)
        }
        let target = crop.map { pixels(displayed(sanitized($0), mirrored: mirrored), in: frame) }
            ?? CGRect(origin: .zero, size: frame)
        return fitted(covering: target, aspect: aspect, in: frame)
    }

    /// The smallest rect of `aspect` that covers `target`, centered on it,
    /// shrunk to fit `frame` and moved inside it.
    static func fitted(covering target: CGRect, aspect: CGFloat, in frame: CGSize) -> CGRect {
        var size = target.width / max(target.height, .ulpOfOne) > aspect
            ? CGSize(width: target.width, height: target.width / aspect)
            : CGSize(width: target.height * aspect, height: target.height)
        if size.width > frame.width { size = CGSize(width: frame.width, height: frame.width / aspect) }
        if size.height > frame.height { size = CGSize(width: frame.height * aspect, height: frame.height) }
        let x = (target.midX - size.width / 2).clamped(to: 0...max(0, frame.width - size.width))
        let y = (target.midY - size.height / 2).clamped(to: 0...max(0, frame.height - size.height))
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// `region` (pixels of the picture as shown, flipped if `mirrored`) as
    /// a crop to store: normalized to the unmirrored picture.
    public static func crop(fromRegion region: CGRect, in frame: CGSize, mirrored: Bool) -> CGRect {
        guard frame.width > 0, frame.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let normalized = CGRect(x: region.minX / frame.width, y: region.minY / frame.height,
                                width: region.width / frame.width, height: region.height / frame.height)
        return sanitized(displayed(normalized, mirrored: mirrored))
    }

    /// A crop of `aspect` around the faces found in a few frames of the
    /// camera (`faces`: one box per frame, normalized, top-left origin,
    /// unmirrored): the head and shoulders, with the face a little above
    /// the middle. `nil` without a face.
    public static func faceCrop(faces: [CGRect], in frame: CGSize, aspect: CGFloat) -> CGRect? {
        guard !faces.isEmpty, frame.width > 0, frame.height > 0, aspect > 0, aspect.isFinite else { return nil }
        // The median face, so one frame looking away doesn't move the crop.
        let centerX = median(faces.map(\.midX)) * frame.width
        let centerY = median(faces.map(\.midY)) * frame.height
        let faceHeight = median(faces.map(\.height)) * frame.height
        let height = max(faceHeight * faceScale, min(frame.width, frame.height) * minimumSize)
        let size = CGSize(width: height * aspect, height: height)
        let target = CGRect(x: centerX - size.width / 2, y: centerY + height * faceDrop - size.height / 2,
                            width: size.width, height: size.height)
        let region = fitted(covering: target, aspect: aspect, in: frame)
        return crop(fromRegion: region, in: frame, mirrored: false)
    }

    /// `rect` flipped left to right when the picture is mirrored. Its own inverse.
    static func displayed(_ rect: CGRect, mirrored: Bool) -> CGRect {
        guard mirrored else { return rect }
        return CGRect(x: 1 - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
    }

    static func pixels(_ rect: CGRect, in frame: CGSize) -> CGRect {
        CGRect(x: rect.minX * frame.width, y: rect.minY * frame.height,
               width: rect.width * frame.width, height: rect.height * frame.height)
    }

    /// `rect` kept inside the unit square, at least a sliver in size.
    static func sanitized(_ rect: CGRect) -> CGRect {
        let width = rect.width.isFinite ? rect.width.clamped(to: 0.01...1) : 1
        let height = rect.height.isFinite ? rect.height.clamped(to: 0.01...1) : 1
        let x = rect.minX.isFinite ? rect.minX.clamped(to: 0...(1 - width)) : 0
        let y = rect.minY.isFinite ? rect.minY.clamped(to: 0...(1 - height)) : 0
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func median(_ values: [CGFloat]) -> CGFloat {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
