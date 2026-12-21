import XCTest
@testable import Volocal

/// Speech output that records the order of everything the pipeline asks of it (M03).
@MainActor
final class FakeSpeaker: SegmentSpeaker {
    var log: [String] = []
    private(set) var playbackEpoch = 0
    var firstFrameDelayMs = 0
    var audibleLeadMs = 40
    var frames = 1                 // 0 = synthesis produced nothing
    private var playingUntil = Date.distantPast
    private(set) var scheduledTexts: [String] = []
    var playMs = 150
    private(set) var speakAt: [String: Date] = [:]

    func speak(_ text: String, waitForPlayback: Bool, epoch: Int?, hooks: SegmentHooks) async -> TTSManager.SpokenStats {
        log.append("speak:\(text)")
        speakAt[text] = Date()
        var st = TTSManager.SpokenStats()
        if firstFrameDelayMs > 0 { try? await Task.sleep(for: .milliseconds(firstFrameDelayMs)) }
        guard !Task.isCancelled else { log.append("cancelled:\(text)"); return st }
        if let epoch, epoch != playbackEpoch { log.append("stale:\(text)"); return st }
        guard frames > 0 else { return st }
        scheduledTexts.append(text)
        st.chunks = frames
        let epochNow = playbackEpoch
        // This segment is heard once the earlier audio is done; it then plays for 150 ms.
        let start = max(Date(), playingUntil)
        playingUntil = start.addingTimeInterval(Double(playMs) / 1000)
        log.append("began:\(text)")
        hooks.onBegan()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(start.timeIntervalSinceNow, 0)))
            guard self.playbackEpoch == epochNow else { return }
            self.log.append("audible:\(text)")
            hooks.onAudible()
        }
        if waitForPlayback { await finishPlayback() }
        return st
    }

    var isSynthesizing = false
    var queuedLeadSeconds = 0.0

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
final class SegmentTimingTests: XCTestCase {
    private func make(_ given: FakeSpeaker? = nil) -> (VoicePipeline, FakeSpeaker) {
        let speaker = given ?? FakeSpeaker()
        let p = VoicePipeline()
        p.speechOverride = speaker
        return (p, speaker)
    }

    private func waitForTurnEnd(_ p: VoicePipeline, timeout: TimeInterval = 10) async throws {
        try await Task.sleep(for: .milliseconds(150))
        let end = Date().addingTimeInterval(timeout)
        while Date() < end, !(p.state == .listening || p.state == .idle) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(p.state == .listening || p.state == .idle, "turn did not finish: \(p.state)")
    }

    private func run(_ script: [String], delayMs: Int = 0, speaker: FakeSpeaker? = nil) async throws -> (VoicePipeline, FakeSpeaker) {
        let (p, s) = make(speaker)
        let backend = ScriptedBackend(script: script); backend.delayMs = delayMs
        p.llmManager.backendOverride = backend
        p.debugInjectUtterance("hello")
        try await waitForTurnEnd(p)
        return (p, s)
    }

    // The mood reaches the face when its segment starts to play, in segment order, never earlier.
    func testMoodFiresAtSegmentPlaybackStartInOrder() async throws {
        var fired: [String] = []
        let (p, s) = make()
        let sub = p.moodEvents.sink { fired.append("\($0.mood.rawValue)@\($0.intensity)@\(s.log.count)") }
        p.llmManager.backendOverride = ScriptedBackend(script: ["tok:[mood:happy:3]Great news! ", "tok:[mood:sad]Oh no."])
        p.debugInjectUtterance("hi")
        try await waitForTurnEnd(p)
        sub.cancel()
        XCTAssertEqual(s.log.filter { $0.hasPrefix("began") || $0.hasPrefix("audible") },
                       ["began:Great news!", "audible:Great news!", "began:Oh no.", "audible:Oh no."])
        XCTAssertEqual(p.moodFires.map { "\($0.seg):\($0.mood):\($0.reason)" }, ["0:happy:3:playback", "1:sad:2:playback"])
        XCTAssertEqual(fired.count, 2)
        // sad is not applied while the first segment is still audible: it fired after "audible:Oh no." was logged.
        let afterFirst = s.log.firstIndex(of: "audible:Great news!")!
        XCTAssertGreaterThan(fired[0].split(separator: "@").last.map { Int($0)! } ?? 0, afterFirst)
        XCTAssertEqual(p.currentMood?.mood, .sad)
        XCTAssertEqual(p.segmentsBegun, 2)
        XCTAssertEqual(p.moodLog, ["happy@3 seg=0", "sad@2 seg=1"])
    }

    // A mid-sentence tag ends the sentence at the tag; the text after it takes the new mood.
    func testMidReplyTagSplitsAndAssociatesWithTheFollowingText() async throws {
        let (p, s) = try await run(["tok:[mood:happy]I love it, ", "tok:[mood:angry:3]but this part is awful! ", "tok:[mood:proud]Done."])
        XCTAssertEqual(s.scheduledTexts, ["I love it,", "but this part is awful!", "Done."])
        XCTAssertEqual(p.moodFires.map(\.mood), ["happy:2", "angry:3", "proud:2"])
        XCTAssertEqual(p.moodFires.map(\.seg), [0, 1, 2])
    }

    // A tag with no text after it becomes a mood-only segment that fires after the previous audio finished.
    func testTrailingMoodFiresAfterTheLastSegmentPlayed() async throws {
        let (p, s) = try await run(["tok:[mood:happy]Bye now. ", "tok:[mood:sleepy]"])
        XCTAssertEqual(s.scheduledTexts, ["Bye now."])
        XCTAssertEqual(p.moodFires.map { "\($0.seg):\($0.mood):\($0.reason)" }, ["0:happy:2:playback", "1:sleepy:2:silent"])
        XCTAssertLessThan(s.log.firstIndex(of: "audible:Bye now.")!, s.log.count)
        XCTAssertGreaterThanOrEqual(p.moodFires[1].atMs, p.moodFires[0].atMs + 100, "sleepy waited for the 150 ms segment to play out")
        XCTAssertEqual(p.currentMood?.mood, .sleepy)
    }

    // Text that normalises to nothing (emoji only, *sighs*) is a mood-only segment too, and is never sent to TTS.
    func testSilentSegmentCarriesItsMood() async throws {
        let (p, s) = try await run(["tok:[mood:happy]Hello there. ", "tok:[mood:embarrassed]\u{1F600}"])
        XCTAssertEqual(s.scheduledTexts, ["Hello there."])
        XCTAssertEqual(p.moodFires.last?.mood, "embarrassed:2")
        XCTAssertEqual(p.moodFires.last?.reason, "silent")
    }

    func testStageDirectionsAreNeverSpokenButStayInTheTranscript() async throws {
        let (p, s) = try await run(["tok:[mood:warm]*sighs happily* I am **really** glad ", "tok:*smiles*. Truly."])
        XCTAssertFalse(s.scheduledTexts.joined(separator: " ").contains("sigh"), "\(s.scheduledTexts)")
        XCTAssertFalse(s.scheduledTexts.joined().contains("*"))
        XCTAssertTrue(s.scheduledTexts.joined(separator: " ").contains("really glad"))
        XCTAssertTrue(p.conversationHistory.last?.text.contains("*sighs happily*") ?? false)
    }

    // Synthesis produced nothing: the mood still arrives (fallback), never held indefinitely.
    func testMoodFallsBackWhenNothingCouldBeSpoken() async throws {
        let sp = FakeSpeaker(); sp.frames = 0
        let (p, _) = try await run(["tok:[mood:scared:3]Who is there?"], speaker: sp)
        XCTAssertEqual(p.moodFires.map { "\($0.mood):\($0.reason)" }, ["scared:3:nospeech"])
        XCTAssertEqual(p.currentMood?.mood, .scared)
    }

    // R3-12: a restart before the first frame stops synthesis; no stale frame is ever scheduled.
    func testRestartCancelsInFlightSynthesisAndDropsItsMood() async throws {
        let sp = FakeSpeaker(); sp.firstFrameDelayMs = 400
        let (p, s) = make(sp)
        p.llmManager.backendOverride = ScriptedBackend(script: ["tok:[mood:sad:3]Oh no! ", "tok:Really", "reset:restart", "tok:[mood:happy]Fresh start."])
        (p.llmManager.backendOverride as? ScriptedBackend)?.delayMs = 60
        p.debugInjectUtterance("hi")
        try await waitForTurnEnd(p, timeout: 15)
        XCTAssertEqual(s.scheduledTexts, ["Fresh start."], "stale frames: \(s.log)")
        XCTAssertFalse(p.moodFires.contains { $0.mood.hasPrefix("sad") })
        XCTAssertEqual(p.moodFires.map(\.mood), ["happy:2"])
        XCTAssertEqual(p.restartCount, 1)
        XCTAssertTrue(s.log.contains("stop"))
    }

    // An interrupt drops pending moods and announces itself; nothing fires afterwards.
    func testInterruptDropsPendingMoods() async throws {
        let sp = FakeSpeaker(); sp.firstFrameDelayMs = 300
        let (p, _) = make(sp)
        var reasons: [VoicePipeline.InterruptReason] = []
        let sub = p.interruptEvents.sink { reasons.append($0) }
        p.llmManager.backendOverride = ScriptedBackend(script: ["tok:[mood:excited:3]Wow, look at that! ", "tok:[mood:sad]And that."])
        p.debugInjectUtterance("hi")
        try await Task.sleep(for: .milliseconds(100))
        p.resetChat()   // interrupts the live turn
        try await Task.sleep(for: .milliseconds(700))
        sub.cancel()
        XCTAssertEqual(reasons, [.user])
        XCTAssertTrue(p.moodFires.isEmpty, "\(p.moodFires)")
        XCTAssertNil(p.currentMood)
    }

    // inject_assistant path: the same ordering with the reply fed one character at a time.
    func testInjectAssistantCharByChar() async throws {
        let (p, s) = make()
        p.debugInjectAssistant("<think>hmm</think>[mood:happy]Great! [mood:sad]Oh no.", chunk: 1)
        try await waitForTurnEnd(p)
        XCTAssertEqual(s.scheduledTexts, ["Great!", "Oh no."])
        XCTAssertEqual(p.moodFires.map(\.mood), ["happy:2", "sad:2"])
        XCTAssertEqual(p.conversationHistory.last?.text, "Great! Oh no.")
    }

    func testAngleBracketMoodFormIsConsumedAndNotSpoken() async throws {
        let (p, s) = try await run(["tok:<mood:excited:3>Wow, ", "tok:<mood:calm>nice day."])
        XCTAssertEqual(s.scheduledTexts.joined(separator: " ").contains("<"), false)
        XCTAssertEqual(p.moodLog.count, 2)
        XCTAssertEqual(p.moodFires.first?.mood, "excited:3")
    }
}

/// Parser/normaliser pieces M03 owns.
// target: sim
final class StageDirectionTests: XCTestCase {
    func testActionSpanFilter() {
        XCTAssertEqual(ActionSpanFilter.strip("Hello *waves* there"), "Hello  there")
        XCTAssertEqual(ActionSpanFilter.strip("**bold** text"), "bold text")
        XCTAssertEqual(ActionSpanFilter.strip("a * b * c"), "a  b  c")
        XCTAssertEqual(ActionSpanFilter.strip("unclosed *span here"), "unclosed span here")
    }

    func testFilterIsChunkInvariant() {
        let text = "Well *takes a deep breath* okay. **Sure** thing *smiles*"
        let whole = ActionSpanFilter.strip(text)
        for size in [1, 2, 3, 7] {
            var f = ActionSpanFilter(); var out = ""
            var i = text.startIndex
            while i < text.endIndex {
                let j = text.index(i, offsetBy: size, limitedBy: text.endIndex) ?? text.endIndex
                out += f.feed(String(text[i..<j])); i = j
            }
            out += f.finish()
            XCTAssertEqual(out, whole, "chunk \(size)")
        }
        XCTAssertEqual(whole, "Well  okay. Sure thing ")
    }

    func testNormalizeStripsStageDirectionsAndAngleTags() {
        XCTAssertEqual(TTSText.normalize("*sighs*"), "")
        XCTAssertEqual(TTSText.normalize("Fine *rolls eyes* then."), "Fine then.")
        XCTAssertEqual(TTSText.normalize("<mood:happy>Hi there"), "Hi there")
        XCTAssertEqual(TTSText.normalize("Hi <mood:ha"), "Hi")
    }

    func testAngleBracketTagParses() {
        var p = MoodTagParser()
        let chunks = p.feed("<mood:scared:3>Who") + p.feed("'s there?") + p.finish()
        XCTAssertEqual(chunks.first, .mood(.scared, intensity: 3))
        XCTAssertEqual(MoodTagParserTests.merge(chunks).last, .text("Who's there?"))
        var q = MoodTagParser(expectTag: false)
        XCTAssertEqual(MoodTagParserTests.merge(q.feed("1 < 2 and <b>x</b>") + q.finish()), [.text("1 < 2 and <b>x</b>")])
    }
}

/// `TTSManager.watchAudible` on the real audio engine: a segment is "audible" only once the player runs and the
/// audio queued before it has played (decision 2, M03).
// target: sim
@MainActor
final class AudibleHookTests: XCTestCase {
    private func tone(_ seconds: Double, rate: Double) -> [Float] {
        (0..<Int(seconds * rate)).map { Float(0.05 * sin(2 * Double.pi * 330 * Double($0) / rate)) }
    }

    func testAudibleWaitsForPlayerStartAndForTheLeadAhead() async throws {
        let engine = SharedAudioEngine()
        engine.start()
        defer { engine.stop() }
        let tts = TTSManager()
        tts.sharedAudio = engine
        let sr = engine.ttsFormat.sampleRate
        var times: [String: Double] = [:]
        let t0 = CFAbsoluteTimeGetCurrent()
        func mark(_ k: String) { times[k] = CFAbsoluteTimeGetCurrent() - t0 }

        // Segment A: synthesis running slower than real time (lead target 2 s), 0.3 s is below it, so the player does not run yet.
        engine.bridge.levels.beginAudibleSpan()
        engine.setGenerationActive(true)
        engine.setSynthesisOutlook(remaining: 2, rate: 0.5)
        let leadA = engine.leadSeconds, playingA = engine.isPlayerRunning
        engine.scheduleTTSBuffer(tone(0.3, rate: sr))
        XCTAssertFalse(engine.isPlayerRunning, "held until the lead target or the end of synthesis")
        tts.watchAudible({ mark("A") }, lead: leadA, wasPlaying: playingA, scheduledAt: CFAbsoluteTimeGetCurrent())
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(times["A"], "not audible while the player is held")
        engine.setGenerationActive(false)          // synthesis done: the player starts
        mark("start")
        for _ in 0..<250 where times["A"] == nil { try await Task.sleep(for: .milliseconds(10)) }   // output spin-up + tap
        XCTAssertNotNil(times["A"], "audible once the player runs and its audio reaches the output")
        XCTAssertGreaterThanOrEqual(times["A"]!, times["start"]! - 0.001)

        // First segment from a stopped player: the hook waits for the audio to reach the output tap, not just for play().
        if engine.isOutputTapInstalled {
            engine.stopPlayback()
            engine.bridge.levels.beginAudibleSpan()
            engine.setGenerationActive(true)
            engine.setSynthesisOutlook(remaining: 1, rate: 2)
            engine.scheduleTTSBuffer(tone(0.6, rate: sr))
            let t1 = CFAbsoluteTimeGetCurrent()
            var firedAudible: Bool?
            tts.watchAudible({ firedAudible = engine.bridge.levels.audibleSpanStarted }, lead: 0, wasPlaying: false, scheduledAt: t1)
            try await Task.sleep(for: .milliseconds(900))
            if let f = firedAudible { XCTAssertTrue(f, "first segment hook fired before its audio reached the output") }
            engine.stopPlayback()
        }

        // Segment B: scheduled while A (0.3 s) is still playing: audible only after A's remaining audio.
        let before = CFAbsoluteTimeGetCurrent() - t0
        let leadB = engine.leadSeconds, playingB = engine.isPlayerRunning
        engine.scheduleTTSBuffer(tone(0.3, rate: sr))
        let scheduledB = CFAbsoluteTimeGetCurrent()
        tts.watchAudible({ mark("B") }, lead: leadB, wasPlaying: playingB, scheduledAt: scheduledB)
        try await Task.sleep(for: .milliseconds(900))
        let b = try XCTUnwrap(times["B"], "B never became audible")
        XCTAssertTrue(playingB || leadB == 0)
        XCTAssertGreaterThanOrEqual(b - before, leadB - 0.02, "B fired before the audio ahead of it had played (lead \(leadB))")

        // Stopping playback drops a pending notification.
        engine.setGenerationActive(true)
        engine.scheduleTTSBuffer(tone(0.2, rate: sr))
        tts.watchAudible({ mark("C") }, lead: 0, wasPlaying: false, scheduledAt: CFAbsoluteTimeGetCurrent())
        engine.stopPlayback()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(times["C"])
    }
}
