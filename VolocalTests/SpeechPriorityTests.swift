import XCTest
@testable import Volocal

// target: sim
/// Scheduling rules that keep speech flowing when synthesis is slower than real time (SpeechPriority, the
/// pipeline's tail handling, clause-sized synthesis calls).
@MainActor
final class SpeechPriorityTests: XCTestCase {
    func testLLMYieldsOnlyWhileSynthesisHasWorkAndTheQueuedAudioIsShort() {
        let y = SpeechPriority.llmShouldYield
        XCTAssertTrue(y(true, 1.0))
        XCTAssertFalse(y(false, 1.0), "synthesis has nothing to do: the LLM decodes the next sentence")
        XCTAssertFalse(y(true, SpeechPriority.comfortLead + 0.1), "enough audio queued to cover decode steps")
    }

    func testWaitReturnsAtOnceWhenNotBehindAndReleasesWhenSynthesisCatchesUp() async {
        let none = await SpeechPriority.waitWhileBehind { false }
        XCTAssertEqual(none, 0)
        let t0 = Date()
        var polls = 0
        let waited = await SpeechPriority.waitWhileBehind(pollMs: 10) { polls += 1; return polls < 8 }
        XCTAssertGreaterThan(waited, 0.05)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0)
    }

    func testWaitIsBoundedSoAStuckSynthesisCannotFreezeTheLLM() async {
        let waited = await SpeechPriority.waitWhileBehind(pollMs: 10, maxSeconds: 0.15) { true }
        XCTAssertGreaterThanOrEqual(waited, 0.15)
        XCTAssertLessThan(waited, 1.0)
    }

    func testClauseLimitAppliesWhenSynthesisIsSlowOrThermalSerial() {
        XCTAssertNil(SpeechPriority.clauseLimit(rateIdle: 1.25, serialize: false))
        XCTAssertEqual(SpeechPriority.clauseLimit(rateIdle: 0.8, serialize: false), 80)
        XCTAssertEqual(SpeechPriority.clauseLimit(rateIdle: 1.3, serialize: true), 80)
    }

    func testLongSentenceSplitsAtClauseBoundariesWhenLimited() {
        let b = SentenceBuffer()
        var out: [String] = []
        b.onSentenceReady = { out.append($0) }
        b.clauseLimit = 60
        b.append("The little dragon walked down to the village, where the baker was already awake, and he asked for some flour")
        b.flush()
        XCTAssertEqual(out.joined(separator: " "), "The little dragon walked down to the village, where the baker was already awake, and he asked for some flour")
        XCTAssertGreaterThan(out.count, 1)
        XCTAssertTrue(out.dropLast().allSatisfy { $0.hasSuffix(",") && $0.count <= 60 }, "\(out)")
    }

    func testSentencesStayWholeWithoutALimitOrUnderIt() {
        for limit in [nil, 200] as [Int?] {
            let b = SentenceBuffer()
            var out: [String] = []
            b.onSentenceReady = { out.append($0) }
            b.clauseLimit = limit
            b.append("Short one, with a comma and nothing else to say here today. ")
            b.flush()
            XCTAssertEqual(out, ["Short one, with a comma and nothing else to say here today."])
        }
    }

    // The next sentence is synthesized while the previous one still plays (the tail wait is interrupted), so the
    // player never waits for a whole sentence of start-up after the previous one ended.
    func testNextSentenceSynthesizesWhileThePreviousStillPlays() async throws {
        let speaker = FakeSpeaker()
        speaker.playMs = 1000
        let p = VoicePipeline()
        p.speechOverride = speaker
        let backend = ScriptedBackend(script: ["tok:The first sentence is here. ", "tok:The second one follows. "])
        backend.delayMs = 150
        p.llmManager.backendOverride = backend
        p.debugInjectUtterance("hi")
        let end = Date().addingTimeInterval(10)
        while Date() < end, !(p.state == .listening || p.state == .idle) || speaker.scheduledTexts.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        let first = try XCTUnwrap(speaker.speakAt["The first sentence is here."])
        let second = try XCTUnwrap(speaker.speakAt["The second one follows."])
        XCTAssertLessThan(second.timeIntervalSince(first), 0.8, "second sentence waited for the first to finish playing")
    }

    func testLLMYieldsToQueuedSpeechInThePipeline() {
        let speaker = FakeSpeaker()
        let p = VoicePipeline()
        p.speechOverride = speaker
        XCTAssertFalse(p.llmShouldYieldToSpeech(), "nothing to synthesize")
        speaker.isSynthesizing = true
        XCTAssertTrue(p.llmShouldYieldToSpeech(), "a sentence in synthesis and no audio queued: the LLM waits its turn")
        speaker.queuedLeadSeconds = SpeechPriority.comfortLead + 1
        XCTAssertFalse(p.llmShouldYieldToSpeech(), "enough audio queued: the LLM decodes alongside")
    }

    func testStartGateGrowsWithTheQueuedAudioAndHasASafetyMargin() {
        // synthesis at an average 1.0x: the gate still covers a slow stretch (0.9x) and every sentence start
        let g = SpeechPriority.startGate(chars: 400, secondsPerChar: 0.065, rateIdle: 1.0, segments: 8, minimum: 0.3, maximum: 10)
        XCTAssertEqual(g, 26 * (1 / 0.9 - 1) + 8 * 0.25, accuracy: 0.01)
        // faster synthesis: only the sentence starts
        XCTAssertEqual(SpeechPriority.startGate(chars: 400, secondsPerChar: 0.065, rateIdle: 1.5, segments: 8, minimum: 0.3, maximum: 10),
                       26 * (1 / 0.9 - 1) + 2, accuracy: 0.01, "the rate is capped at 0.9 for the margin")
        XCTAssertEqual(SpeechPriority.startGate(chars: 0, secondsPerChar: 0.065, rateIdle: 1, segments: 0, minimum: 0.3, maximum: 10), 0.3)
        XCTAssertEqual(SpeechPriority.startGate(chars: 5000, secondsPerChar: 0.065, rateIdle: 0.5, segments: 40, minimum: 0.3, maximum: 10), 10)
    }

    func testPreDecodeOnlyStartsWhenItWillFinishWhileTheUserSpeaks() {
        XCTAssertTrue(SpeechPriority.preDecodeFits(tokens: 500, prefillTokensPerSecond: 0), "speed unknown: try it")
        XCTAssertTrue(SpeechPriority.preDecodeFits(tokens: 500, prefillTokensPerSecond: 400))     // 1.25 s on a cool phone
        XCTAssertFalse(SpeechPriority.preDecodeFits(tokens: 500, prefillTokensPerSecond: 100))    // 5 s on the hot one
    }
}
