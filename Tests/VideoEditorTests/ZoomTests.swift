import AppCore
import AutoEdit
import CoreGraphics
import Foundation
import Testing
@testable import VideoEditor

private func zoom(_ start: Double, _ end: Double, rect: CGRect = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), ease: Double = 0.5) -> ZoomSegment {
    ZoomSegment(range: TimeRange(start: start, end: end), rect: rect, easeDuration: ease)
}

private func isInsideFrame(_ rect: CGRect) -> Bool {
    rect.minX >= -1e-9 && rect.minY >= -1e-9 && rect.maxX <= 1 + 1e-9 && rect.maxY <= 1 + 1e-9
}

@Suite("Zoom math")
struct ZoomMathTests {
    @Test func easingIsSymmetricAndBounded() {
        #expect(ZoomMath.ease(0) == 0)
        #expect(ZoomMath.ease(1) == 1)
        #expect(abs(ZoomMath.ease(0.5) - 0.5) < 1e-12)
        for x in stride(from: 0.0, through: 1.0, by: 0.05) {
            #expect(abs(ZoomMath.ease(x) + ZoomMath.ease(1 - x) - 1) < 1e-9)
        }
        #expect(ZoomMath.ease(-1) == 0)
        #expect(ZoomMath.ease(2) == 1)
    }

    @Test func progressRampsInHoldsAndRampsOut() {
        let segment = zoom(2, 6, ease: 1)
        #expect(ZoomMath.progress(of: segment, at: 1.9) == 0)
        #expect(ZoomMath.progress(of: segment, at: 2) == 0)
        #expect(abs(ZoomMath.progress(of: segment, at: 2.5) - 0.5) < 1e-9)
        #expect(ZoomMath.progress(of: segment, at: 3) == 1)
        #expect(ZoomMath.progress(of: segment, at: 4.5) == 1)
        #expect(abs(ZoomMath.progress(of: segment, at: 5.5) - 0.5) < 1e-9)
        #expect(ZoomMath.progress(of: segment, at: 6) == 0)
    }

    @Test func shortSegmentStaysContinuous() {
        let segment = zoom(0, 0.6, ease: 1) // shorter than two eases
        let mid = ZoomMath.progress(of: segment, at: 0.3)
        #expect(abs(mid - 1) < 1e-9)
        #expect(ZoomMath.progress(of: segment, at: 0.01) < 0.01)
    }

    @Test func transformInterpolatesFromFullFrame() {
        let segment = zoom(0, 4, ease: 1)
        #expect(ZoomMath.transform(at: -1, zooms: [segment]) == .identity)
        let full = ZoomMath.transform(at: 2, zooms: [segment])
        #expect(full.visibleRect == CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        #expect(abs(full.scale - 2) < 1e-9)
        let half = ZoomMath.transform(at: 0.5, zooms: [segment])
        #expect(abs(half.visibleRect.width - 0.75) < 1e-9)
        #expect(abs(half.visibleRect.minX - 0.125) < 1e-9)
    }

    @Test func rectIsClampedInsideTheFrame() {
        let clamped = ZoomMath.clampInsideFrame(CGRect(x: 0.8, y: -0.2, width: 0.5, height: 0.4))
        #expect(clamped == CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
        let oversized = ZoomMath.clampInsideFrame(CGRect(x: 0.3, y: 0.3, width: 2, height: 2))
        #expect(oversized == CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(ZoomMath.clampInsideFrame(.null) == CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    @Test func visibleRectAlwaysStaysInsideTheFrame() {
        let edgy = zoom(0, 3, rect: CGRect(x: 0.9, y: 0.9, width: 0.3, height: 0.3), ease: 0.7)
        for t in stride(from: -0.5, through: 3.5, by: 0.05) {
            #expect(isInsideFrame(ZoomMath.transform(at: t, zooms: [edgy]).visibleRect))
        }
    }

    @Test func overlappingZoomsPickTheMostZoomedIn() {
        let a = zoom(0, 4, rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), ease: 1)
        let b = zoom(3.5, 8, rect: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5), ease: 1)
        // At 3.6: a eases out (~0.94 → progress of 0.4 ramp), b just started.
        #expect(ZoomMath.transform(at: 3.6, zooms: [a, b]).visibleRect.minX < 0.25)
        #expect(ZoomMath.transform(at: 5, zooms: [a, b]).visibleRect.minX == 0.5)
    }

    @Test func zoomRectFromCenterAndScale() {
        let rect = ZoomSegment.rect(center: CGPoint(x: 0.95, y: 0.05), scale: 2)
        #expect(rect == CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
        #expect(ZoomSegment(range: TimeRange(start: 0, end: 1), rect: rect).scale == 2)
    }
}

@Suite("Auto zoom")
struct AutoZoomTests {
    private func suggestion(_ start: Double, _ end: Double, _ x: Double = 0.5, _ y: Double = 0.5) -> ZoomSuggestion {
        ZoomSuggestion(range: TimeRange(start: start, end: end), center: CGPoint(x: x, y: y), scale: 2)
    }

    @Test func suggestionsBecomeAutomaticZooms() throws {
        let zooms = AutoZoom.segments(from: [suggestion(4, 8, 0.95, 0.05)], mode: .follow)
        let zoom = try #require(zooms.first)
        #expect(zoom.isAutomatic)
        #expect(zoom.mode == .follow)
        #expect(zoom.range == TimeRange(start: 4, end: 8))
        #expect(abs(zoom.scale - 2) < 1e-9)
        // Kept inside the frame.
        #expect(zoom.rect == CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
    }

    @Test func smartZoomUsesTheProjectsSensitivityAndLevel() {
        let sidecar = RecordingSidecar(videoSize: CGSize(width: 100, height: 100), duration: 30, clicks: [
            RecordingSidecar.Click(time: 5, location: CGPoint(x: 0.3, y: 0.3), context: .content),
        ])
        let activity = ZoomActivity(sidecar: sidecar)
        let balanced = AutoZoom.segments(for: activity, settings: ZoomSettings(defaultScale: 3), sourceDuration: 30, mode: .fixed)
        #expect(balanced.count == 1)
        #expect(abs((balanced.first?.scale ?? 0) - 3) < 1e-9)
        // One plain click isn't enough at Fewer.
        let fewer = AutoZoom.segments(for: activity, settings: ZoomSettings(sensitivity: .fewer), sourceDuration: 30, mode: .fixed)
        #expect(fewer.isEmpty)
    }

    @Test func applyingSuggestionsKeepsManualAndAdjustedZooms() throws {
        var project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/a.mp4"), sourceDuration: 30)
        let manual = project.addZoom(at: 4, duration: 3)
        project.applyAutoZooms(AutoZoom.segments(from: [suggestion(4.5, 6), suggestion(14, 16), suggestion(22, 24)], mode: .follow))
        #expect(project.zooms.count == 3) // the one overlapping the manual zoom is dropped
        #expect(project.zooms.contains(manual))

        // The user changes one automatic zoom; re-running keeps it.
        var adjusted = try #require(project.zooms.first { $0.range.start == 14 })
        adjusted.range.end = 17
        project.updateZoom(adjusted)
        #expect(project.zooms.first { $0.id == adjusted.id }?.isUserAdjusted == true)

        project.applyAutoZooms(AutoZoom.segments(from: [suggestion(26, 28)], mode: .follow))
        #expect(project.zooms.map(\.range.start) == [4, 14, 26])
    }

    @Test func removingAutomaticZoomsKeepsTheOnesYouChanged() throws {
        var project = VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/a.mp4"), sourceDuration: 30)
        project.applyAutoZooms(AutoZoom.segments(from: [suggestion(2, 4), suggestion(10, 12)], mode: .fixed))
        var first = try #require(project.zooms.first)
        first.isInstant = true
        project.updateZoom(first)
        project.removeAutomaticZooms()
        #expect(project.zooms.map(\.id) == [first.id])
    }
}

@Suite("Zoom lane")
struct ZoomLaneTests {
    private func project() -> VideoEditProject {
        VideoEditProject(sourceURL: URL(fileURLWithPath: "/tmp/a.mp4"), sourceDuration: 30, zoomSettings: .standard)
    }

    @Test func splitMakesTwoZoomsWithTheSameSettings() throws {
        var project = project()
        let zoom = project.addZoom(at: 2, duration: 6, mode: .follow)
        let split = project.splitZoom(id: zoom.id, at: 5)
        let second = try #require(split)
        #expect(project.zooms.count == 2)
        #expect(project.zooms[0].range == TimeRange(start: 2, end: 5))
        #expect(second.range == TimeRange(start: 5, end: 8))
        #expect(second.mode == .follow)
        #expect(second.id != zoom.id)
        // Too close to an end: nothing happens.
        #expect(project.splitZoom(id: zoom.id, at: 2.1) == nil)
    }

    @Test func duplicateGoesRightAfterWhenThereIsRoom() throws {
        var project = project()
        let zoom = project.addZoom(at: 2, duration: 3)
        let duplicated = project.duplicateZoom(id: zoom.id)
        let copy = try #require(duplicated)
        #expect(copy.range == TimeRange(start: 5, end: 8))
        #expect(!copy.isAutomatic)
        let late = project.addZoom(at: 29.8, duration: 0.2)
        #expect(project.duplicateZoom(id: late.id) == nil)
    }

    @Test func turningOffKeepsTheZoomButHidesIt() {
        var project = project()
        let zoom = project.addZoom(at: 2, duration: 3)
        project.setZoomEnabled(false, id: zoom.id)
        #expect(project.zooms.count == 1)
        let track = ZoomTrack(zooms: project.zooms, settings: project.zoomSettings)
        #expect(track.transform(at: 3) == .identity)
        #expect(track.isEmpty)
    }

    @Test func applyLevelToAllKeepsEachCenter() {
        var project = project()
        let a = project.addZoom(at: 2, duration: 3, center: CGPoint(x: 0.3, y: 0.3))
        _ = project.addZoom(at: 10, duration: 3, center: CGPoint(x: 0.7, y: 0.6))
        project.applyZoomScaleToAll(3)
        #expect(project.zooms.allSatisfy { abs($0.scale - 3) < 1e-9 })
        let first = project.zooms.first { $0.id == a.id }
        #expect(abs((first?.center.x ?? 0) - 0.3) < 1e-9)
    }

    @Test func newZoomsUseTheDefaultLevel() {
        var project = project()
        project.zoomSettings?.defaultScale = 2.5
        let zoom = project.addZoom(at: 1)
        #expect(abs(zoom.scale - 2.5) < 1e-9)
    }

    @Test func zoomsSavedBeforeSmartZoomDecodeAsFixedAndOn() throws {
        let json = """
        {"id":"\(UUID().uuidString)","range":{"start":1,"end":4},"rect":[[0.25,0.25],[0.5,0.5]],"easeDuration":0.5,"isAutomatic":true}
        """
        let zoom = try JSONDecoder().decode(ZoomSegment.self, from: Data(json.utf8))
        #expect(zoom.mode == .fixed)
        #expect(zoom.isEnabled)
        #expect(!zoom.isInstant)
        #expect(!zoom.isUserAdjusted)
        #expect(zoom.isReplaceable)
    }

    @Test func projectsRoundTripZoomSettings() throws {
        var project = project()
        project.zoomSettings = ZoomSettings(animation: .calm, startsFull: true, sensitivity: .more, defaultScale: 1.5)
        _ = project.addZoom(at: 1, mode: .follow)
        let decoded = try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(project))
        #expect(decoded == project)
    }
}
