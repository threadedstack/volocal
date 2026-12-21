import Combine
import SwiftUI
import XCTest
@testable import Volocal

// target: sim (pure UI-state logic: no model, audio, thermal, lock or performance dependency)
@MainActor
final class FaceHomeTests: XCTestCase {
    /// The flicker fix: 60 streamed tokens in a burst reach the transcript view as a few coalesced updates
    /// (<= 10 Hz), the final text is exact, and nothing is published once the overlay stops.
    func testStreamedTokensAreCoalescedToTenHz() async throws {
        let pipeline = VoicePipeline()
        let model = TranscriptModel()
        model.start(pipeline: pipeline)
        var publishes = 0
        let sub = model.$streaming.dropFirst().sink { _ in publishes += 1 }
        pipeline.testSetState(.processing)
        var text = ""
        for i in 0..<60 {
            text += "w\(i) "
            pipeline.currentResponse = text
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.streaming, text, "the last token is never dropped by coalescing")
        XCTAssertLessThanOrEqual(publishes, 6, "~300 ms of tokens at <= 10 Hz, not one publish per token (\(publishes))")
        model.stop()
        pipeline.currentResponse = "after stop"
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(model.streaming, "", "nothing is observed while the overlay is hidden")
        sub.cancel()
    }

    func testChipLabelFollowsModeAndRouteHealth() {
        let r = RouteStatus.shared
        r.set(.ok)
        XCTAssertEqual(r.chipLabel(mode: .localOnly), "Local")
        XCTAssertEqual(r.chipLabel(mode: .remoteOnly), "Remote")
        r.set(.fallback, detail: "timeout")
        XCTAssertEqual(r.chipLabel(mode: .remotePreferredWithLocalFallback), "Fallback: local")
        r.set(.unavailable)
        XCTAssertEqual(r.chipLabel(mode: .remoteOnly), "Remote unavailable")
        r.set(.ok)
    }

    func testSceneCountersIncrementOncePerBackgroundForegroundCycle() {
        let t = SceneTracker.shared
        let (b, f) = (t.backgroundCount, t.foregroundCount)
        t.handle(.inactive); t.handle(.active)
        XCTAssertEqual(t.foregroundCount, f, "inactive -> active is not a foreground")
        t.handle(.inactive); t.handle(.background); t.handle(.inactive); t.handle(.active)
        XCTAssertEqual(t.backgroundCount, b + 1)
        XCTAssertEqual(t.foregroundCount, f + 1)
    }

    func testDrawerToggles() {
        let h = FaceHomeState.shared
        h.drawerVisible = false
        h.toggleDrawer(); XCTAssertTrue(h.drawerVisible)
        h.toggleDrawer(); XCTAssertFalse(h.drawerVisible)
    }
}
