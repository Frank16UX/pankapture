import CoreImage
import Foundation
import Testing
@testable import VideoEditor

/// Cropping the webcam picture by hand or around the face (PRD CAM-9).
@Suite("Camera framing")
struct CameraFramingTests {
    private let frame = CGSize(width: 1920, height: 1080)

    private func close(_ a: CGRect, _ b: CGRect, within tolerance: CGFloat = 0.5) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
    }

    @Test func withoutACropTheMiddleShows() {
        let region = CameraFraming.region(crop: nil, in: frame, aspect: 1, mirrored: false)
        #expect(close(region, CGRect(x: 420, y: 0, width: 1080, height: 1080)))
        let wide = CameraFraming.region(crop: nil, in: frame, aspect: 4.0 / 3, mirrored: true)
        #expect(close(wide, CGRect(x: 240, y: 0, width: 1440, height: 1080)))
    }

    /// The crop is what must show; a layer of another aspect shows a little
    /// more around it, centered on it.
    @Test func theCropIsCoveredAtTheLayersAspect() {
        let crop = CGRect(x: 0.6, y: 0.1, width: 0.2, height: 0.3)
        // 384 × 324 px, widened to a 384 px square around its center (1344, 270).
        let region = CameraFraming.region(crop: crop, in: frame, aspect: 1, mirrored: false)
        #expect(close(region, CGRect(x: 1152, y: 78, width: 384, height: 384)))
        // Mirrored, the same part of the picture is on the other side.
        let mirrored = CameraFraming.region(crop: crop, in: frame, aspect: 1, mirrored: true)
        #expect(close(mirrored, CGRect(x: 384, y: 78, width: 384, height: 384)))
    }

    @Test func aCropAtTheEdgeStaysInsideThePicture() {
        let region = CameraFraming.region(crop: CGRect(x: 0.95, y: 0.9, width: 0.1, height: 0.3), in: frame, aspect: 1, mirrored: false)
        #expect(region.minX >= 0 && region.minY >= 0)
        #expect(region.maxX <= frame.width + 0.001 && region.maxY <= frame.height + 0.001)
        // Wider than the picture is tall: as big as it can be.
        let huge = CameraFraming.region(crop: CGRect(x: 0, y: 0, width: 1, height: 1), in: frame, aspect: 1, mirrored: false)
        #expect(close(huge, CGRect(x: 420, y: 0, width: 1080, height: 1080)))
    }

    @Test func aRegionBecomesTheSameCrop() {
        let crop = CGRect(x: 0.55, y: 0.2, width: 0.3, height: 0.3 * 1920 / 1080)
        for mirrored in [false, true] {
            let region = CameraFraming.region(crop: crop, in: frame, aspect: 1, mirrored: mirrored)
            let back = CameraFraming.crop(fromRegion: region, in: frame, mirrored: mirrored)
            #expect(close(back, crop, within: 0.0001), "mirrored: \(mirrored)")
        }
    }

    @Test func aFaceIsFramedHeadAndShoulders() throws {
        let face = CGRect(x: 0.45, y: 0.3, width: 0.1, height: 0.18)
        // One frame looking away doesn't move the crop.
        let away = CGRect(x: 0.05, y: 0.6, width: 0.05, height: 0.09)
        let crop = try #require(CameraFraming.faceCrop(faces: [face, face, away, face, face], in: frame, aspect: 1))
        let pixels = CGRect(x: crop.minX * frame.width, y: crop.minY * frame.height,
                            width: crop.width * frame.width, height: crop.height * frame.height)
        #expect(abs(pixels.width - pixels.height) < 1, "square, for a round camera")
        #expect(abs(pixels.height - face.height * frame.height * CameraFraming.faceScale) < 1)
        #expect(abs(crop.midX - face.midX) < 0.001, "centered across")
        #expect(crop.contains(face))
        #expect(crop.midY > face.midY, "the face a little above the middle")
        #expect(CameraFraming.faceCrop(faces: [], in: frame, aspect: 1) == nil)
    }

    @Test func resizingKeepsTheAspectAndStaysInside() {
        let start = CGRect(x: 0.3, y: 0.2, width: 0.4, height: 0.4)
        // Dragging the bottom-right corner right grows it about the top-left.
        let grown = CameraCropSheet.resized(start, from: .bottomTrailing, by: CGSize(width: 0.1, height: 0), heightPerWidth: 1,
                                            minimumWidth: 0.05)
        #expect(close(grown, CGRect(x: 0.3, y: 0.2, width: 0.5, height: 0.5), within: 0.0001))
        // Dragging the top-left corner far out stops at the top edge,
        // holding the bottom-right corner.
        let clamped = CameraCropSheet.resized(start, from: .topLeading, by: CGSize(width: -1, height: -1), heightPerWidth: 1,
                                              minimumWidth: 0.05)
        #expect(close(clamped, CGRect(x: 0.1, y: 0, width: 0.6, height: 0.6), within: 0.0001))
        // Dragging past the opposite corner leaves the smallest crop.
        let tiny = CameraCropSheet.resized(start, from: .bottomTrailing, by: CGSize(width: -0.4, height: -0.4), heightPerWidth: 1,
                                           minimumWidth: 0.05)
        #expect(close(tiny, CGRect(x: 0.3, y: 0.2, width: 0.05, height: 0.05), within: 0.0001))
    }

    /// Projects saved before CAM-9 open without a crop; a crop is saved.
    @Test func cropsAreSavedAndOldProjectsOpen() throws {
        let old = #"{"isVisible":true,"center":[0.5,0.5],"size":0.25,"shape":"circle","isMirrored":true}"#
        let decoded = try JSONDecoder().decode(CameraOverlay.self, from: Data(old.utf8))
        #expect(decoded.crop == nil)
        var camera = CameraOverlay.standard
        camera.crop = CGRect(x: 0.2, y: 0.1, width: 0.3, height: 0.5)
        let again = try JSONDecoder().decode(CameraOverlay.self, from: JSONEncoder().encode(camera))
        #expect(again == camera)
    }

    /// The layer shows the cropped part of the webcam, the same part
    /// whether or not the camera is mirrored.
    @Test func theLayerShowsTheCrop() throws {
        let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        // Left half red, right half blue.
        let size = CGSize(width: 160, height: 90)
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: 80, height: 90))
        let blue = CIImage(color: CIColor(red: 0, green: 0, blue: 1)).cropped(to: CGRect(x: 80, y: 0, width: 80, height: 90))
        let webcam = blue.composited(over: red).cropped(to: CGRect(origin: .zero, size: size))
        for mirrored in [false, true] {
            for (crop, expectsBlue) in [(CGRect(x: 0.6, y: 0.2, width: 0.3, height: 0.6), true),
                                        (CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.6), false)] {
                var project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/x.mp4"), sourceDuration: 10)
                project.background.padding = 0
                project.camera = CameraOverlay(center: CGPoint(x: 0.5, y: 0.5), size: 0.8, shape: .square, isMirrored: mirrored, crop: crop)
                let plan = RenderPlan(project: project, sourceSize: CGSize(width: 320, height: 180), hasCameraTrack: true)
                let rect = try #require(plan.cameraRect)
                let layer = try #require(FrameRenderer(plan: plan).cameraLayer(webcam, at: 0))
                var pixel = [UInt8](repeating: 0, count: 4)
                context.render(layer, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: rect.midX, y: rect.midY, width: 1, height: 1),
                               format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
                #expect((pixel[2] > 200) == expectsBlue && (pixel[0] > 200) != expectsBlue,
                        "mirrored: \(mirrored), crop: \(crop)")
            }
        }
    }
}
