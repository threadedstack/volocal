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

    func testClauseLimitAppliesWhenSynthesisIsSlow() {
        XCTAssertNil(SpeechPriority.clauseLimit(rateIdle: 1.25))
        XCTAssertEqual(SpeechPriority.clauseLimit(rateIdle: 0.8), 80)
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

    // A reply whose first sentence runs on (no full stop in 90+ characters) speaks its first clause at once; later
    // sentences stay whole, and a reset re-arms the rule for the next reply.
    func testFirstSentenceSpeaksAtItsFirstClause() {
        let b = SentenceBuffer()
        var out: [String] = []
        b.onSentenceReady = { out.append($0) }
        b.append("I would love to tell you a story, but I must admit that stories are best told with a friend to")
        XCTAssertEqual(out, ["I would love to tell you a story,"])
        b.append(" share, and so on, and so forth in one long breath. Next")
        XCTAssertEqual(out, ["I would love to tell you a story,", "but I must admit that stories are best told with a friend to share, and so on, and so forth in one long breath."])
        b.reset(); out = []
        b.append("Another long opening line goes on and on, and then it keeps going without end")
        XCTAssertEqual(out, ["Another long opening line goes on and on,"])
    }

    func testSpeechRunsDryOnlyWithNothingInWorkAndLittleAudioQueued() {
        let d = SpeechPriority.speechRunsDry
        XCTAssertTrue(d(false, 0), "the player is dry and nothing is coming")
        XCTAssertTrue(d(false, SpeechPriority.dryLead - 0.1))
        XCTAssertFalse(d(false, SpeechPriority.dryLead + 0.1), "audio still queued: the sentence stays whole")
        XCTAssertFalse(d(true, 0), "a segment is in synthesis or waiting: it is heard next")
    }

    // A later sentence stays whole while audio is queued, and is spoken from its first clause on when the player is
    // about to fall silent (a short sentence followed by a long one).
    func testLaterSentenceSpeaksAtItsFirstClauseWhenThePlayerRunsDry() {
        let b = SentenceBuffer()
        var out: [String] = []
        var dry = false
        b.onSentenceReady = { out.append($0) }
        b.speechRunsDry = { dry }
        b.append("He kept the light. The storm that night was the worst he had ever seen, but")
        XCTAssertEqual(out, ["He kept the light."], "audio queued: the second sentence waits for its end")
        dry = true
        b.append(" he")
        XCTAssertEqual(out, ["He kept the light.", "The storm that night was the worst he had ever seen,"])
        dry = false
        b.append(" climbed the stairs, one by one, and lit the lamp. Then")
        XCTAssertEqual(out.last, "but he climbed the stairs, one by one, and lit the lamp.")
        XCTAssertEqual(out.count, 3)
    }

    func testParagraphBreakAfterAFullStopEndsTheSentence() {
        let b = SentenceBuffer()
        var out: [String] = []
        b.onSentenceReady = { out.append($0) }
        b.append("The lamp was lit.\n\nThe ships came home. \n And")
        XCTAssertEqual(out, ["The lamp was lit.", "The ships came home."])
        b.append(" he slept.\n\nthe end")
        XCTAssertEqual(out.count, 2, "no capital after the break: not taken for a sentence end")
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

    // A segment taken off the queue is speech work from that moment, before the speaker reports synthesis.
    func testSegmentHandedToTheSpeakerCountsAsSpeechWork() async throws {
        let speaker = FakeSpeaker()
        speaker.firstFrameDelayMs = 300
        let p = VoicePipeline()
        p.speechOverride = speaker
        p.llmManager.backendOverride = ScriptedBackend(script: ["tok:The first sentence is here. "])
        p.debugInjectUtterance("hi")
        let end = Date().addingTimeInterval(10)
        while Date() < end, !speaker.log.contains(where: { $0.hasPrefix("speak:") }) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(speaker.isSynthesizing)
        XCTAssertTrue(p.llmShouldYieldToSpeech(), "the sentence is with the speaker: the LLM waits its turn")
        while Date() < end, !(p.state == .listening || p.state == .idle) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(p.llmShouldYieldToSpeech(), "the sentence is spoken: nothing left to wait for")
    }

    // In the pipeline: with no audio queued and nothing in synthesis the second sentence is spoken from its first clause;
    // with audio queued it stays whole.
    func testLaterSentenceIsCutAtItsFirstClauseOnlyWhenThePlayerRunsDry() async throws {
        for (lead, expected) in [(0.0, ["He kept the light.", "The storm that night was the worst he had ever seen,", "but he climbed on."]),
                                 (2.0, ["He kept the light.", "The storm that night was the worst he had ever seen, but he climbed on."])] {
            let speaker = FakeSpeaker()
            speaker.queuedLeadSeconds = lead
            let p = VoicePipeline()
            p.speechOverride = speaker
            let backend = ScriptedBackend(script: ["tok:He kept the light. ", "tok:The storm that night was the worst he had ever seen, but ", "tok:he climbed on. "])
            backend.delayMs = 150
            p.llmManager.backendOverride = backend
            p.debugInjectUtterance("hi")
            let end = Date().addingTimeInterval(10)
            while Date() < end, !(p.state == .listening || p.state == .idle) || speaker.scheduledTexts.count < expected.count { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(speaker.scheduledTexts, expected, "lead \(lead)")
        }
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
}
