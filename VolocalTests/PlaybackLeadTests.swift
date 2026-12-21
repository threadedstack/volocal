// target: sim
import XCTest
@testable import Volocal

final class PlaybackLeadTests: XCTestCase {
    /// Starting with the required lead, playback never overtakes synthesis before the sentence is done.
    func testLeadCoversSlowSynthesis() {
        for (remaining, rate) in [(6.0, 0.68), (3.0, 0.85), (10.0, 0.5)] {
            let lead = SharedAudioEngine.requiredLead(remaining: remaining, rate: rate)
            let synthesisWall = remaining / rate
            XCTAssertGreaterThanOrEqual(lead + remaining + 1e-9, synthesisWall, "remaining=\(remaining) rate=\(rate)")
        }
    }

    func testFastSynthesisStartsAlmostAtOnceAndLeadIsBounded() {
        XCTAssertEqual(SharedAudioEngine.requiredLead(remaining: 8, rate: 1.3), SharedAudioEngine.minLead)
        XCTAssertEqual(SharedAudioEngine.requiredLead(remaining: 60, rate: 0.1), SharedAudioEngine.maxLead)
    }
}
