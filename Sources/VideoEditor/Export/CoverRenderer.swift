import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The cover template (PRD CH-4, ADR-53): a frame of the video filling the
/// canvas, a scrim, and the title over the date and duration. It's the
/// shared video's poster and its link preview. Drawn on content, so its
/// colors are fixed rather than themed.
public enum CoverRenderer {
    public static let size = CGSize(width: 1920, height: 1080)
    static let margin: CGFloat = 112
    static let titleSize: CGFloat = 84
    static let detailsSize: CGFloat = 38

    /// The cover for `frame` (`nil` draws a plain dark canvas).
    public static func render(frame: CGImage?, title: String, date: Date, duration: Double, size: CGSize = size) -> CGImage? {
        let width = Int(size.width), height = Int(size.height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        let canvas = CGRect(origin: .zero, size: size)
        let scale = size.height / Self.size.height
        context.interpolationQuality = .high

        if let frame {
            context.draw(frame, in: aspectFill(CGSize(width: frame.width, height: frame.height), in: canvas))
        } else {
            context.setFillColor(CGColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1))
            context.fill(canvas)
        }

        // Scrim: darker toward the bottom, where the text sits.
        let colors = [CGColor(gray: 0, alpha: 0.78), CGColor(gray: 0, alpha: 0.35), CGColor(gray: 0, alpha: 0)] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors, locations: [0, 0.38, 0.7]) {
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
        }

        let margin = Self.margin * scale
        let textWidth = size.width - 2 * margin
        let details = line(detailsText(date: date, duration: duration), size: Self.detailsSize * scale, weight: .medium, alpha: 0.82)
        context.textPosition = CGPoint(x: margin, y: margin)
        CTLineDraw(details, context)

        let titleLines = wrapped(title.trimmingCharacters(in: .whitespacesAndNewlines), size: Self.titleSize * scale, width: textWidth, maxLines: 2)
        var baseline = margin + detailsSize * scale * 1.15 + 24 * scale
        for title in titleLines.reversed() {
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(title, nil, &descent, nil)
            baseline += descent
            context.textPosition = CGPoint(x: margin, y: baseline)
            CTLineDraw(title, context)
            baseline += Self.titleSize * scale * 1.08 - descent
        }
        return context.makeImage()
    }

    /// "Dec 11, 2026 · 4:32".
    public static func detailsText(date: Date, duration: Double) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        let total = max(0, Int(duration.rounded()))
        let length = total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
        return "\(formatter.string(from: date)) · \(length)"
    }

    public static func jpeg(_ image: CGImage, quality: Double = 0.86) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func aspectFill(_ image: CGSize, in rect: CGRect) -> CGRect {
        guard image.width > 0, image.height > 0 else { return rect }
        let factor = max(rect.width / image.width, rect.height / image.height)
        let size = CGSize(width: image.width * factor, height: image.height * factor)
        return CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
    }

    private static func attributes(size: CGFloat, weight: NSFont.Weight, alpha: CGFloat) -> [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: CGColor(gray: 1, alpha: alpha)]
    }

    private static func line(_ text: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat) -> CTLine {
        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes(size: size, weight: weight, alpha: alpha)))
    }

    /// Up to `maxLines` lines of `width`; the last one ends in "…" if the
    /// text doesn't fit.
    static func wrapped(_ text: String, size: CGFloat, width: CGFloat, maxLines: Int) -> [CTLine] {
        guard !text.isEmpty else { return [] }
        let attributes = attributes(size: size, weight: .semibold, alpha: 1)
        let string = NSAttributedString(string: text, attributes: attributes)
        let typesetter = CTTypesetterCreateWithAttributedString(string)
        let length = string.length
        var lines: [CTLine] = []
        var index = 0
        while index < length, lines.count < maxLines {
            let count = CTTypesetterSuggestLineBreak(typesetter, index, Double(width))
            guard count > 0 else { break }
            if lines.count == maxLines - 1, index + count < length {
                let rest = CTTypesetterCreateLine(typesetter, CFRange(location: index, length: length - index))
                let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
                lines.append(CTLineCreateTruncatedLine(rest, Double(width), .end, ellipsis) ?? rest)
                break
            }
            lines.append(CTTypesetterCreateLine(typesetter, CFRange(location: index, length: count)))
            index += count
        }
        return lines
    }
}
