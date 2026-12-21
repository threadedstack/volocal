import XCTest
@testable import Volocal

// target: sim (pure UI-state logic and static face rendering)
@MainActor
final class MoodGalleryTests: XCTestCase {
    func testSelectionAndIntensityDrivePreviewNotLiveFace() {
        let g = MoodGalleryState.shared
        let live = FaceController.shared
        let liveMood = live.mood
        g.setIntensity(3)
        g.select(.angry)
        XCTAssertEqual(g.selected, .angry)
        XCTAssertEqual(g.intensity, 3)
        XCTAssertEqual(g.preview.mood, .angry)
        XCTAssertEqual(g.preview.intensity, 3)
        XCTAssertEqual(live.mood, liveMood, "browsing the gallery never moves the live face")
        g.setIntensity(9)
        XCTAssertEqual(g.intensity, 3, "intensity clamps to 1...3")
        g.setIntensity(2)
        g.select(.neutral)
    }

    func testPlayAllWalksEveryMoodAndStops() async throws {
        let g = MoodGalleryState.shared
        XCTAssertEqual(MoodGalleryState.playOrder.count, Mood.allCases.count)
        XCTAssertEqual(Set(MoodGalleryState.playOrder).count, Mood.allCases.count, "every mood once")
        g.startPlaying()
        XCTAssertTrue(g.playing)
        g.stopPlaying()
        XCTAssertFalse(g.playing)
    }

    func testSnapJumpsStraightToTargetPose() {
        let h = FaceController()
        h.drivesGovernor = false
        h.apply(mood: .surprised, intensity: 3)
        h.snap()
        XCTAssertEqual(h.current, h.target, "snap lands exactly on the mood's pose")
        XCTAssertEqual(h.target, Mood.surprised.expression(intensity: 3))
        XCTAssertNotEqual(h.target, Mood.neutral.expression(intensity: 2))
    }
}
