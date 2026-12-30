import XCTest
@testable import Volocal

/// Turn flow (conversation-feel plan L4): the latency predictor, the acknowledgement chooser and the cache key.
// target: sim (pure logic: no model, audio hardware or timing dependency)
final class TurnFlowTests: XCTestCase {

    // MARK: Predictor

    func testMedianOfOddAndEvenCounts() {
        var p = LatencyPredictor()
        XCTAssertNil(p.median)
        p.add(900); XCTAssertEqual(p.median, 900)
        p.add(100); XCTAssertEqual(p.median, 500)
        p.add(300); XCTAssertEqual(p.median, 300)
    }

    func testMedianCoversOnlyTheRecentTurns() {
        var p = LatencyPredictor()
        for v in [10_000.0, 10_000, 10_000] + Array(repeating: 200.0, count: LatencyPredictor.window) { p.add(v) }
        XCTAssertEqual(p.samples.count, LatencyPredictor.window)
        XCTAssertEqual(p.median, 200, "the slow turns left the window")
    }

    func testPredictedWaitIsWhatIsLeftAfterTheElapsedTime() {
        var p = LatencyPredictor()
        XCTAssertNil(p.predictedWait(elapsedMs: 0), "no measured turn, no prediction")
        p.replace(with: [2000, 2000, 2000])
        XCTAssertEqual(p.predictedWait(elapsedMs: 150), 1850)
        XCTAssertEqual(p.predictedWait(elapsedMs: 5000), 0)
    }

    func testBadSamplesAreIgnored() {
        var p = LatencyPredictor()
        p.add(.nan); p.add(-1); p.add(.infinity)
        XCTAssertTrue(p.samples.isEmpty)
    }

    // MARK: Form

    func testFormOfWhatWasSaid() {
        XCTAssertEqual(BackchannelForm.classify("Why is the sky blue?"), .question)
        XCTAssertEqual(BackchannelForm.classify("how do I bake bread"), .question)
        XCTAssertEqual(BackchannelForm.classify("Do you like jazz"), .question)
        XCTAssertEqual(BackchannelForm.classify("Tell me a story about a robot"), .request)
        XCTAssertEqual(BackchannelForm.classify("Can you tell me the time?"), .request)
        XCTAssertEqual(BackchannelForm.classify("please turn the volume down"), .request)
        XCTAssertEqual(BackchannelForm.classify("I had a long day at work"), .statement)
        XCTAssertEqual(BackchannelForm.classify(""), .statement)
    }

    func testEveryFormHasTwoPhrasesSoOneIsAlwaysLeft() {
        for f in BackchannelForm.allCases { XCTAssertGreaterThanOrEqual(Set(f.phrases).count, 2, f.rawValue) }
        XCTAssertEqual(Set(BackchannelForm.allPhrases).count, BackchannelForm.allPhrases.count)
    }

    // MARK: Chooser

    private let durations: [String: Double] = ["Good question.": 1.0, "Let me think.": 1.4, "One moment.": 0.9, "Mm-hm.": 0.5]

    func testSpokenOnlyWhenTheWaitIsLongerThanThePhrase() {
        var c = BackchannelChooser()
        let short = c.choose(form: .question, predictedMs: 900, durations: durations) { _ in 0 }
        XCTAssertNil(short.phrase)
        XCTAssertEqual(short.skip, .tooShortWait)
        let equal = c.choose(form: .question, predictedMs: 1000, durations: durations) { _ in 0 }
        XCTAssertNil(equal.phrase, "a wait equal to the phrase is not longer than it")
        let long = c.choose(form: .question, predictedMs: 1100, durations: durations) { _ in 0 }
        XCTAssertEqual(long.phrase, "Good question.", "only the phrase shorter than the wait is eligible")
    }

    func testOnlyPhrasesShorterThanTheWaitAreOffered() {
        let c = BackchannelChooser()
        XCTAssertEqual(c.eligible(form: .question, predictedMs: 1200, durations: durations), ["Good question."])
        XCTAssertEqual(Set(c.eligible(form: .question, predictedMs: 3000, durations: durations)), ["Good question.", "Let me think."])
    }

    func testNoPredictionNoPhrase() {
        var c = BackchannelChooser()
        let r = c.choose(form: .request, predictedMs: nil, durations: durations) { _ in 0 }
        XCTAssertNil(r.phrase); XCTAssertEqual(r.skip, .noPrediction)
    }

    func testNotRenderedIsToldApartFromTooShort() {
        var c = BackchannelChooser()
        let r = c.choose(form: .request, predictedMs: 5000, durations: [:]) { _ in 0 }
        XCTAssertNil(r.phrase); XCTAssertEqual(r.skip, .notRendered)
    }

    func testNeverTheSameTwiceInARow() {
        var c = BackchannelChooser()
        var previous: String?
        for i in 0..<12 {
            let form = BackchannelForm.allCases[i % 3]
            let r = c.choose(form: form, predictedMs: 10_000, durations: durations) { n in i % n }
            let phrase = try! XCTUnwrap(r.phrase)
            XCTAssertNotEqual(phrase, previous)
            XCTAssertTrue(form.phrases.contains(phrase))
            previous = phrase
        }
    }

    func testTheLastOneStaysLastWhenTheSecondIsTooLong() {
        var c = BackchannelChooser()
        XCTAssertEqual(c.choose(form: .question, predictedMs: 1200, durations: durations) { _ in 0 }.phrase, "Good question.")
        // Only "Good question." fits 1200 ms and it was just spoken: nothing is spoken rather than repeating it.
        let again = c.choose(form: .question, predictedMs: 1200, durations: durations) { _ in 0 }
        XCTAssertNil(again.phrase)
    }

    // MARK: Cache key and cache

    func testKeyChangesWithVoiceEffectBreathingModelAndPhrase() {
        let base = BackchannelKey(voice: "alba", effect: true, breathing: true, model: "stateful", phrase: "Mm-hm.")
        var names = Set([base.fileName])
        for k in [BackchannelKey(voice: "marius", effect: true, breathing: true, model: "stateful", phrase: "Mm-hm."),
                  BackchannelKey(voice: "alba", effect: false, breathing: true, model: "stateful", phrase: "Mm-hm."),
                  BackchannelKey(voice: "alba", effect: true, breathing: false, model: "stateful", phrase: "Mm-hm."),
                  BackchannelKey(voice: "alba", effect: true, breathing: true, model: "legacy", phrase: "Mm-hm."),
                  BackchannelKey(voice: "alba", effect: true, breathing: true, model: "stateful", phrase: "Hello again.")] {
            XCTAssertTrue(names.insert(k.fileName).inserted, k.fileName)
        }
    }

    func testKeyFileNameIsStableAndFileSafe() {
        let k = BackchannelKey(voice: "al/ba", effect: true, breathing: false, model: "", phrase: "Good question.")
        XCTAssertEqual(k.fileName, BackchannelKey(voice: "al/ba", effect: true, breathing: false, model: "", phrase: "Good question.").fileName)
        XCTAssertFalse(k.fileName.contains("/"))
        XCTAssertEqual(BackchannelKey.fnv("Mm-hm."), BackchannelKey.fnv("Mm-hm."))
        XCTAssertNotEqual(BackchannelKey.fnv("Mm-hm."), BackchannelKey.fnv("Hello again."))
    }

    func testCacheRoundTripsThroughDiskPerKey() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = BackchannelKey(voice: "alba", effect: true, breathing: true, model: "m", phrase: "Mm-hm.")
        let b = BackchannelKey(voice: "alba", effect: false, breathing: true, model: "m", phrase: "Mm-hm.")
        let cache = BackchannelCache(directory: dir)
        XCTAssertFalse(cache.has(a))
        cache.store([0.1, -0.2, 0.3], for: a)
        XCTAssertEqual(BackchannelCache(directory: dir).samples(for: a), [0.1, -0.2, 0.3], "a new instance reads it from disk")
        XCTAssertNil(BackchannelCache(directory: dir).samples(for: b), "another effect setting is another file")
    }

    func testTurnReportCarriesTheStagesRelativeToTheEndOfTheUtterance() {
        var t = TurnLatency(turn: 3, text: "hi", endAt: 1000)
        t.finalAt = 1040; t.prefillDoneAt = 1300; t.firstTokenAt = 1500; t.firstAudioAt = 1900; t.speechStartAt = 2000
        let r = t.report
        let s = r["stagesMs"] as? [String: Any]
        XCTAssertEqual(s?["finalTranscript"] as? Double, 40)
        XCTAssertEqual(s?["firstToken"] as? Double, 500)
        XCTAssertEqual(s?["speechStart"] as? Double, 1000)
        XCTAssertEqual(r["firstTokenAfterFinalMs"] as? Double, 460)
    }
}

/// Speech output that records what the pipeline asks of it, with a cached acknowledgement that takes `renderedMs` to play.
@MainActor
final class RenderedSpeaker: SegmentSpeaker {
    var log: [String] = []
    private(set) var playbackEpoch = 0
    var isSynthesizing = false
    var queuedLeadSeconds = 0.0
    var renderedMs = 300
    private var playingUntil = Date.distantPast

    func speak(_ text: String, waitForPlayback: Bool, epoch: Int?, hooks: SegmentHooks) async -> TTSManager.SpokenStats {
        log.append("speak:\(text)")
        var st = TTSManager.SpokenStats()
        st.chunks = 1
        playingUntil = max(Date(), playingUntil).addingTimeInterval(0.05)
        hooks.onBegan(); hooks.onAudible()
        return st
    }

    func playRendered(_ samples: [Float], epoch: Int?, hooks: SegmentHooks, onPlayedBack: (@MainActor () -> Void)?) async -> TTSManager.SpokenStats {
        log.append("rendered")
        var st = TTSManager.SpokenStats()
        st.chunks = 1
        let epochNow = playbackEpoch
        playingUntil = max(Date(), playingUntil).addingTimeInterval(Double(renderedMs) / 1000)
        let until = playingUntil
        hooks.onBegan(); hooks.onAudible()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(until.timeIntervalSinceNow, 0)))
            guard self.playbackEpoch == epochNow else { return }
            self.log.append("playedBack")
            onPlayedBack?()
        }
        return st
    }

    func finishPlayback(until interrupt: (@MainActor () -> Bool)?) async -> Bool {
        let epochNow = playbackEpoch
        while Date() < playingUntil, playbackEpoch == epochNow, !Task.isCancelled {
            if let interrupt, interrupt() { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func stop() { playbackEpoch += 1; playingUntil = .distantPast; log.append("stop") }
}

// target: sim
@MainActor
final class TurnFlowPipelineTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bc-pipe-\(UUID().uuidString)")
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func make(predictedMs: Double, renderedMs: Int = 300) -> (VoicePipeline, RenderedSpeaker) {
        let p = VoicePipeline()
        let s = RenderedSpeaker()
        s.renderedMs = renderedMs
        p.speechOverride = s
        p.backchannelCache = BackchannelCache(directory: dir)
        let samples = [Float](repeating: 0.1, count: Int(24_000 * Double(renderedMs) / 1000))
        for phrase in BackchannelForm.allPhrases { p.backchannelCache.store(samples, for: p.backchannelKey(phrase)) }
        p.latencyPredictor.replace(with: [predictedMs, predictedMs, predictedMs])
        return (p, s)
    }

    private func waitForTurnEnd(_ p: VoicePipeline, timeout: TimeInterval = 10) async throws {
        // The injected utterance began its turn synchronously: the phase is `processing` until the turn ends.
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !(p.state == .listening || p.state == .idle) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(p.state == .listening || p.state == .idle, "turn did not finish: \(p.state)")
    }

    // A long predicted wait: the acknowledgement plays first, the reply queues behind it, the turn completes, and the reply's own counters are untouched.
    func testAcknowledgementIsQueuedAheadOfTheReply() async throws {
        let (p, s) = make(predictedMs: 5000)
        p.llmManager.backendOverride = ScriptedBackend(script: ["tok:[mood:happy]Sure thing. "])
        p.debugInjectUtterance("Why is the sky blue?")
        try await waitForTurnEnd(p)
        XCTAssertEqual(Array(s.log.prefix(2)), ["rendered", "speak:Sure thing."], "the reply queued behind the acknowledgement: \(s.log)")
        XCTAssertFalse(s.log.contains("stop"))
        let t = try XCTUnwrap(p.turnLatencies.last)
        XCTAssertTrue(BackchannelForm.question.phrases.contains(try XCTUnwrap(t.backchannel)), "chosen by the form of what was said")
        XCTAssertGreaterThan(try XCTUnwrap(t.predictedWaitMs), try XCTUnwrap(t.backchannelMs))
        XCTAssertNil(t.backchannelSkip)
        XCTAssertEqual(p.segmentsBegun, 1, "the acknowledgement is not a reply segment")
        XCTAssertEqual(p.moodFires.map(\.seg), [0])
        XCTAssertEqual(p.conversationHistory.last?.text.trimmingCharacters(in: .whitespaces), "Sure thing.", "the acknowledgement is not part of the reply")
    }

    // A wait that is not longer than any phrase plays: nothing is spoken before the reply, and the turn says why.
    func testShortPredictedWaitSpeaksNothingBeforeTheReply() async throws {
        let (p, s) = make(predictedMs: 100)
        p.llmManager.backendOverride = ScriptedBackend(script: ["tok:[mood:happy]Sure thing. "])
        p.debugInjectUtterance("Why is the sky blue?")
        try await waitForTurnEnd(p)
        XCTAssertFalse(s.log.contains("rendered"))
        let t = try XCTUnwrap(p.turnLatencies.last)
        XCTAssertNil(t.backchannel)
        XCTAssertEqual(t.backchannelSkip, "wait-not-longer-than-phrase")
    }

    // The first turn of a session has no measurement: no prediction, no acknowledgement.
    func testNoMeasuredTurnNoAcknowledgement() async throws {
        let (p, s) = make(predictedMs: 5000)
        p.latencyPredictor.replace(with: [])
        p.llmManager.backendOverride = ScriptedBackend(script: ["tok:[mood:happy]Sure thing. "])
        p.debugInjectUtterance("Tell me a story.")
        try await waitForTurnEnd(p)
        XCTAssertFalse(s.log.contains("rendered"))
        XCTAssertEqual(p.turnLatencies.last?.backchannelSkip, "no-prediction")
    }

    // A reply that restarts (another model took over) before it said anything leaves the acknowledgement playing: it is not cut, the new reply follows it.
    func testRestartOfTheReplyDoesNotCutTheAcknowledgement() async throws {
        let (p, s) = make(predictedMs: 5000, renderedMs: 400)
        p.llmManager.backendOverride = ScriptedBackend(script: ["reset:restart", "tok:[mood:happy]Again. "])
        p.debugInjectUtterance("Why is the sky blue?")
        try await waitForTurnEnd(p)
        XCTAssertEqual(p.restartCount, 1)
        XCTAssertFalse(s.log.contains("stop"), "nothing stopped the player: \(s.log)")
        XCTAssertEqual(Array(s.log.prefix(2)), ["rendered", "speak:Again."])
        XCTAssertNotNil(p.turnLatencies.last?.backchannel)
    }

    // The same acknowledgement is not spoken twice in a row across turns of the same form.
    func testSuccessiveTurnsDoNotRepeatTheAcknowledgement() async throws {
        let (p, _) = make(predictedMs: 5000)
        p.llmManager.backendOverride = ScriptedBackend(script: ["tok:[mood:happy]Sure thing. "])
        var spoken: [String] = []
        for q in ["Why is the sky blue?", "How do planes fly?", "What is a prime number?", "Where do rivers start?"] {
            p.latencyPredictor.replace(with: [5000, 5000, 5000])
            p.debugInjectUtterance(q)
            try await waitForTurnEnd(p)
            spoken.append(try XCTUnwrap(p.turnLatencies.last?.backchannel))
        }
        for i in 1..<spoken.count { XCTAssertNotEqual(spoken[i], spoken[i - 1], "\(spoken)") }
    }
}
