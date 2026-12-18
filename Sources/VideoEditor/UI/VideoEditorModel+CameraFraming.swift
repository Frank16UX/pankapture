import AVFoundation
import CoreGraphics
import Foundation

/// Cropping the webcam picture, by hand or around the face (PRD CAM-9).
extension VideoEditorModel {
    /// Only the recorded webcam can be cropped; a camera clip shows whole.
    var canFrameCamera: Bool { media?.camera != nil }

    /// Sets the part of the webcam picture to show (`nil`: the middle), as
    /// one undo step.
    func setCameraCrop(_ crop: CGRect?) {
        edit { project in
            var camera = project.camera ?? .standard
            camera.crop = crop
            project.camera = camera
        }
    }

    /// The webcam frame at the playhead (upright, unmirrored), `width`
    /// pixels wide, to crop on.
    func cameraPicture(width: Int) async -> CGImage? {
        guard let media, let camera = media.camera else { return nil }
        let time = min(max(playhead, camera.firstFrameTime, camera.timeRange.start), camera.timeRange.end)
        return try? await Self.movieFrame(url: media.url, trackID: camera.trackID, at: time, width: width)
    }

    /// A crop of the layer's shape around the face, found in a few frames
    /// of the camera on this Mac; `nil` (with `faceMessage` saying why) when
    /// there's no face to center on.
    func faceCrop() async -> CGRect? {
        guard let media, let camera = media.camera, !isFindingFace else { return nil }
        isFindingFace = true
        faceMessage = nil
        defer { isFindingFace = false }
        let result = await CameraFaceFinder.find(url: media.url, trackID: camera.trackID,
                                                 from: max(camera.firstFrameTime, camera.timeRange.start), to: camera.timeRange.end)
        let aspect = CGFloat((project.camera ?? .standard).shape.aspect)
        guard let crop = CameraFraming.faceCrop(faces: result.faces, in: result.frameSize, aspect: aspect) else {
            faceMessage = "No face was found in the camera."
            return nil
        }
        return crop
    }

    /// Crops the camera around the face, as one undo step.
    func centerCameraOnFace() async {
        guard let crop = await faceCrop() else { return }
        setCameraCrop(crop)
    }
}
