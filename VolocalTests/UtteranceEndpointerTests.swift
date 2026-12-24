import XCTest
@testable import Volocal

// target: sim (pure logic on synthetic 16 kHz buffers; no model, audio hardware or network)
final class UtteranceEndpointerTests: XCTestCase {
    private func noise(_ ms: Int) -> [Float] {
        (0..<(ms * 16)).map { i in 0.08 * sin(Float(i) * 0.37) + 0.03 * sin(Float(i) * 1.9) }
    }
    private func silence(_ ms: Int) -> [Float] { [Float](repeating: 0, count: ms * 16) }

    /// Feeds `audio` in buffers of `bufMs` (the offset moves the chunk alignment) and counts the endpoints due.
    /// `modelEouAfterFirst` simulates the model's own EOU finalizing the utterance right after the first endpoint.
    private func endpoints(_ audio: [Float], debounce: Int, bufMs: Int = 85, resetOnDue: Bool = true,
                           finalizeOnFirstSpeech: Bool = false) -> Int {
        var e = SilenceEndpointer()
        if finalizeOnFirstSpeech { e.noteFinalized() }
        var n = 0
        var i = 0
        let step = bufMs * 16
        while i < audio.count {
            let end = min(i + step, audio.count)
            if e.feed(Array(audio[i..<end]), debounceMs: debounce) {
                n += 1
                if resetOnDue { e.noteFinalized(); e.reset() }  // the app resets the ASR after each final
            }
            i = end
        }
        return n
    }

    private var twoPhrases: [Float] { noise(1200) + silence(600) + noise(1200) + silence(1500) }

    func testShortDebounceSplitsSixHundredMsPause() {
        for buf in [10, 85, 100, 320] {
            XCTAssertEqual(endpoints(twoPhrases, debounce: 300, bufMs: buf), 2, "buffer \(buf) ms")
        }
    }

    func testLongDebounceKeepsPauseInOneUtterance() {
        for buf in [10, 85, 320] {
            XCTAssertEqual(endpoints(twoPhrases, debounce: 900, bufMs: buf), 1, "buffer \(buf) ms")
        }
    }

    func testNoSpeechNoEndpoint() {
        XCTAssertEqual(endpoints(silence(3000), debounce: 300), 0)
        // A click is not speech.
        XCTAssertEqual(endpoints(silence(500) + noise(30) + silence(2000), debounce: 300), 0)
    }

    func testOneEndpointPerSilenceRunAndNoDoubleAfterModelEou() {
        // Without a reset between, a long silence still yields a single endpoint.
        XCTAssertEqual(endpoints(noise(1000) + silence(3000), debounce: 300, resetOnDue: false), 1)
        // The model's EOU already finalized this utterance: no silence endpoint until the reset.
        XCTAssertEqual(endpoints(noise(1000) + silence(3000), debounce: 300, finalizeOnFirstSpeech: true), 0)
    }

    // MARK: - Arming (a02b: silence only ends a turn while plainly listening)

    func testUnarmedAudioNeverEndsTheTurnButTracksSpeech() {
        var e = SilenceEndpointer()
        // Speech and a long pause while not armed (assistant speaking): nothing fires.
        XCTAssertFalse(e.feed(noise(1200) + silence(1500), debounceMs: 300, armed: false))
        // Armed again during the same silence: the endpoint becomes due (the host decides if that is wanted).
        XCTAssertTrue(e.feed(silence(20), debounceMs: 300, armed: true))
    }

    func testArmingRule() {
        func armed(listening: Bool = true, playing: Bool = false, since: Double? = nil, during: Bool = false) -> Bool {
            SilenceArmingRule.armed(listening: listening, playbackActive: playing, msSincePlaybackEnd: since,
                                    utteranceStartedDuringSpeech: during)
        }
        XCTAssertTrue(armed())
        XCTAssertTrue(armed(since: 5000))
        XCTAssertFalse(armed(listening: false), "speaking / processing / idle uses the model EOU")
        XCTAssertFalse(armed(playing: true))
        XCTAssertFalse(armed(since: 200), "echo tail")
        XCTAssertFalse(armed(since: EchoGuard.tailMs))
        XCTAssertFalse(armed(during: true), "utterance that began during speech / the tail (barge-in, echo)")
    }

    func testArmingStateFollowsPipelineAndPlayback() {
        let a = SilenceArming()
        let bridge = AudioBridge()
        a.attach(bridge)
        XCTAssertFalse(a.isArmed(), "not listening yet")
        a.setListening(true)
        XCTAssertTrue(a.isArmed())
        bridge.isSpeaking = true
        XCTAssertFalse(a.isArmed())
        bridge.isSpeaking = false
        bridge.lastPlaybackEndAt = CFAbsoluteTimeGetCurrent()
        XCTAssertFalse(a.isArmed(), "inside the echo tail")
        XCTAssertTrue(a.isArmed(now: CFAbsoluteTimeGetCurrent() + 2))
        a.setUtteranceDuringSpeech(true)
        XCTAssertFalse(a.isArmed(now: CFAbsoluteTimeGetCurrent() + 2))
        a.setUtteranceDuringSpeech(false)
        a.setListening(false)
        XCTAssertFalse(a.isArmed(now: CFAbsoluteTimeGetCurrent() + 2))
    }

    func testSilenceEndsAConfirmedBargeUtteranceStartedInTheTail() {
        let during = SilenceArmingRule.startedDuringSpeech(true, bargeConfirmed: true)
        XCTAssertFalse(during)
        func armed(_ d: Bool, _ ms: Double) -> Bool {
            SilenceArmingRule.armed(listening: true, playbackActive: false, msSincePlaybackEnd: ms, utteranceStartedDuringSpeech: d)
        }
        XCTAssertFalse(armed(during, 431), "still inside the 600 ms tail")
        XCTAssertTrue(armed(during, 700), "past the tail: silence may end the utterance")
        let echo = SilenceArmingRule.startedDuringSpeech(true, bargeConfirmed: false)
        XCTAssertTrue(echo)
        XCTAssertFalse(armed(echo, 5000), "an unconfirmed utterance that began in the tail ends only on the model's EOU")
    }
}
