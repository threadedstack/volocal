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
}
