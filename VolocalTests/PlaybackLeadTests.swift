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

    /// AU03 (hot phone, synthesis at 0.72x real time, 1.3 s first-chunk latency per sentence): a 34 s reply in five
    /// sentences. The player starts once `lead` seconds are queued and then plays continuously; a pause is any moment
    /// playback has consumed everything synthesized so far. Sized per sentence it pauses at the handoffs; sized for the
    /// backlog it starts later and never runs dry.
    func testBacklogLeadPreventsPausesBetweenSentences() {
        let rate = 0.72, handoff = 1.3
        let sentences = [6.0, 7.0, 6.0, 8.0, 7.0]
        func worstPause(sizedForBacklog: Bool) -> Double {
            let lead = SharedAudioEngine.requiredLead(remaining: sizedForBacklog ? sentences.reduce(0, +) : sentences[0], rate: rate,
                                                      extra: sizedForBacklog ? Double(sentences.count - 1) * handoff : 0)
            // Synthesis timeline: (wall start of audio, audio length) per sentence.
            var segs: [(t0: Double, len: Double)] = []; var t = 0.0
            for len in sentences { segs.append((t + handoff, len)); t += handoff + len / rate }
            func produced(_ w: Double) -> Double {
                segs.reduce(0) { $0 + min(max((w - $1.t0) * rate, 0), $1.len) }
            }
            var w = 0.0
            while produced(w) < min(lead, sentences.reduce(0, +)) { w += 0.01 }
            let start = w
            var pos = 0.0, stalled = 0.0, worst = 0.0
            while w < t + 40, pos < sentences.reduce(0, +) - 0.01 {
                w += 0.01
                if produced(w) - pos > 0.0001 { pos += 0.01; worst = max(worst, stalled); stalled = 0 } else { stalled += 0.01 }
            }
            XCTAssertGreaterThanOrEqual(w, start)
            return worst
        }
        XCTAssertGreaterThan(worstPause(sizedForBacklog: false), 1.5)
        XCTAssertLessThanOrEqual(worstPause(sizedForBacklog: true), 1.5)
    }

    func testOutlookCountsQueuedSentences() {
        let o = TTSManager.outlook(expected: 4, produced: 1, upcomingChars: 100, upcomingSegments: 3, secondsPerChar: 0.07, firstChunkS: 1.0)
        XCTAssertEqual(o.remaining, 3 + 7, accuracy: 1e-9)
        XCTAssertEqual(o.extra, 3, accuracy: 1e-9)
        let none = TTSManager.outlook(expected: 4, produced: 1, upcomingChars: 0, upcomingSegments: 0, secondsPerChar: 0.07, firstChunkS: 1.0)
        XCTAssertEqual(none.remaining, 3, accuracy: 1e-9); XCTAssertEqual(none.extra, 0)
    }
}
