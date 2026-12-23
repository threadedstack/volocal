// target: sim
import XCTest
@testable import Volocal

@MainActor
final class KeepAwakeTests: XCTestCase {
    /// A download that ends while the face is on screen must not let the phone lock (found on the iPhone in T02:
    /// the search model's download at boot ended and the phone locked two minutes into a pause).
    func testADownloadThatEndsDoesNotReleaseTheFacesHold() {
        var states: [Bool] = []
        let tracker = SceneTracker(setIdleTimerDisabled: { states.append($0) })
        tracker.keepAwake(true)
        tracker.keepAwake(true, for: .download)
        tracker.keepAwake(false, for: .download)
        XCTAssertEqual(states, [true, true, true])
        tracker.keepAwake(false)
        XCTAssertEqual(states.last, false)
    }

    func testADownloadKeepsThePhoneAwakeAwayFromTheFace() {
        var states: [Bool] = []
        let tracker = SceneTracker(setIdleTimerDisabled: { states.append($0) })
        tracker.keepAwake(true, for: .download)
        tracker.keepAwake(false)
        XCTAssertEqual(states.last, true)
        tracker.keepAwake(false, for: .download)
        XCTAssertEqual(states.last, false)
    }
}
