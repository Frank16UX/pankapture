import AppCore
import AVFoundation
import CoreGraphics
import Vision

/// Finds the person's face in a few frames of the webcam track, on this
/// Mac, to center the camera's crop on it (PRD CAM-9).
enum CameraFaceFinder {
    /// Frames looked at, spread over the recording.
    static let sampleCount = 9
    /// Frames are scaled to this width first: plenty for a face.
    static let frameWidth = 640

    struct Result: Sendable {
        /// The largest face in each frame that had one: normalized to the
        /// upright, unmirrored picture, top-left origin.
        let faces: [CGRect]
        /// The size of the frames looked at, for their aspect.
        let frameSize: CGSize
    }

    /// The faces in `sampleCount` frames of the camera track `trackID`
    /// between `start` and `end` (source seconds).
    static func find(url: URL, trackID: CMPersistentTrackID, from start: Double, to end: Double) async -> Result {
        let state = Log.signposter.beginInterval("Find camera face")
        defer { Log.signposter.endInterval("Find camera face", state) }

        let span = max(0, end - start)
        var faces: [CGRect] = []
        var frameSize = CGSize.zero
        for index in 0..<sampleCount {
            // Spread out, away from the very start and end.
            let time = start + span * (Double(index) + 0.5) / Double(sampleCount)
            guard let image = try? await VideoEditorModel.movieFrame(url: url, trackID: trackID, at: time, width: frameWidth) else { continue }
            frameSize = CGSize(width: image.width, height: image.height)
            if let face = largestFace(in: image) { faces.append(face) }
        }
        return Result(faces: faces, frameSize: frameSize)
    }

    /// The largest face in `image`, normalized, top-left origin.
    static func largestFace(in image: CGImage) -> CGRect? {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let boxes = (request.results ?? []).map(\.boundingBox)
        guard let box = boxes.max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        // Vision's boxes have a bottom-left origin.
        return CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
    }
}
