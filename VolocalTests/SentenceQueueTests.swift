import XCTest
import AVFoundation
@testable import Volocal

/// A02a: turn tracking, sentence queue races, ASR reset control and audio-engine robustness.
final class SentenceQueueTests: XCTestCase {

    // MARK: TurnTracker sequences

    func testSingleSentenceReturnsToListening() {
        var t = TurnTracker(); t.startListening()
        let r = t.beginTurn()
        XCTAssertEqual(t.phase, .processing)
        XCTAssertTrue(t.segmentQueued(revision: r))
        XCTAssertTrue(t.segmentStarted(revision: r))
        XCTAssertEqual(t.phase, .speaking)
        XCTAssertNil(t.segmentFinished(revision: r), "generation not finished yet")
        XCTAssertEqual(t.generationEnded(revision: r), .complete)
        XCTAssertEqual(t.phase, .listening)
    }

    func testFlushAfterGenerationEndCompletesWhenLastSegmentFinishes() {
        var t = TurnTracker(); t.startListening()
        let r = t.beginTurn()
        XCTAssertTrue(t.segmentQueued(revision: r))
        XCTAssertTrue(t.segmentStarted(revision: r))
        XCTAssertTrue(t.segmentQueued(revision: r))          // flush() emits the tail synchronously
        XCTAssertNil(t.generationEnded(revision: r), "a segment is still pending")
        XCTAssertEqual(t.phase, .speaking, "must not flip to listening before the last sentence")
        XCTAssertNil(t.segmentFinished(revision: r))
        XCTAssertEqual(t.segmentFinished(revision: r), .complete)
        XCTAssertEqual(t.phase, .listening)
    }

    func testReplyWithNoSentencesCompletesAtGenerationEnd() {
        var t = TurnTracker(); t.startListening()
        let r = t.beginTurn()
        XCTAssertEqual(t.generationEnded(revision: r), .complete)
        XCTAssertEqual(t.phase, .listening)
    }

    func testInterruptMidQueueDropsEverythingAndLateCompletionIsIgnored() {
        var t = TurnTracker(); t.startListening()
        let r = t.beginTurn()
        XCTAssertTrue(t.segmentQueued(revision: r))
        XCTAssertTrue(t.segmentStarted(revision: r))
        XCTAssertTrue(t.segmentQueued(revision: r))
        XCTAssertTrue(t.interrupt())
        XCTAssertEqual(t.phase, .listening)
        XCTAssertEqual(t.lastEnd, .interrupted)
        // Late TTS completion / LLM end for the dead turn:
        XCTAssertNil(t.segmentFinished(revision: r))
        XCTAssertNil(t.generationEnded(revision: r))
        XCTAssertFalse(t.segmentQueued(revision: r), "stale sentence between append and callback is dropped")
        XCTAssertEqual(t.phase, .listening)
        XCTAssertEqual(t.pendingSegments, 0)
    }

    func testLateCompletionOfOldTurnCannotCorruptNewTurn() {
        var t = TurnTracker(); t.startListening()
        let old = t.beginTurn()
        XCTAssertTrue(t.segmentQueued(revision: old))
        t.interrupt()
        let new = t.beginTurn()
        XCTAssertTrue(t.segmentQueued(revision: new))
        XCTAssertNil(t.segmentFinished(revision: old))
        XCTAssertNil(t.generationEnded(revision: old))
        XCTAssertEqual(t.phase, .processing)
        XCTAssertEqual(t.pendingSegments, 1)
        XCTAssertNil(t.generationEnded(revision: new))
        XCTAssertEqual(t.segmentFinished(revision: new), .complete)
        XCTAssertEqual(t.phase, .listening)
    }

    func testAudioInterruptionHoldsInterruptedUntilRecovery() {
        var t = TurnTracker(); t.startListening()
        let r = t.beginTurn()
        XCTAssertTrue(t.segmentQueued(revision: r))
        XCTAssertTrue(t.audioInterrupted())
        XCTAssertEqual(t.phase, .interrupted)
        XCTAssertNil(t.segmentFinished(revision: r))
        XCTAssertEqual(t.phase, .interrupted)
        t.audioRecovered(listening: true)
        XCTAssertEqual(t.phase, .listening)
    }

    func testAudioInterruptionWhileIdleStaysIdle() {
        var t = TurnTracker()
        t.audioInterrupted()
        XCTAssertEqual(t.phase, .idle)
        t.audioRecovered(listening: true)
        XCTAssertEqual(t.phase, .idle)
    }

    // MARK: SentenceBuffer is synchronous

    func testSentenceCallbackIsSynchronousWithAppend() {
        let buffer = SentenceBuffer()
        var count = 0
        buffer.onSentenceReady = { _ in count += 1 }
        buffer.append("First sentence here. Second")
        XCTAssertEqual(count, 1, "callback must have run before append returned")
        buffer.flush()
        XCTAssertEqual(count, 2)
    }

    func testInterruptBetweenAppendAndCallbackDropsStaleSentence() {
        // The callback decides on the tracker revision at emit time; an interrupt that lands first makes it stale.
        var t = TurnTracker(); t.startListening()
        let r = t.beginTurn()
        let buffer = SentenceBuffer()
        var queued = 0
        buffer.onSentenceReady = { _ in if t.segmentQueued(revision: r) { queued += 1 } }
        buffer.append("Kept sentence one. ")
        buffer.append("Next")
        t.interrupt()
        buffer.append(" sentence two. More")
        buffer.flush()
        XCTAssertEqual(queued, 1)
        XCTAssertEqual(t.pendingSegments, 0)
    }

    // MARK: History merge

    func testConsecutiveUserMessagesMerge() {
        var h: [ConversationMessage] = []
        h.appendUserMessage("tell me about")
        h.appendUserMessage("black holes")
        XCTAssertEqual(h.count, 1)
        XCTAssertEqual(h[0].text, "tell me about black holes")
        h.append(ConversationMessage(role: .assistant, text: "ok"))
        h.appendUserMessage("thanks")
        XCTAssertEqual(h.map { $0.role }, [.user, .assistant, .user])
    }

    // MARK: ASR reset control (R3-11)

    private final class FakeASR: AsrProcessing, @unchecked Sendable {
        let control: ASRResetControl
        private let lock = NSLock()
        private(set) var latched = false
        private(set) var eouCount = 0
        private(set) var resets = 0
        private(set) var processed = 0
        let eouEvery: Int
        init(control: ASRResetControl, eouEvery: Int) { self.control = control; self.eouEvery = eouEvery }
        func process(_ buffer: AVAudioPCMBuffer) async throws {
            lock.lock(); defer { lock.unlock() }
            processed += 1
            // Like StreamingEouAsrManager: EOU latches until reset().
            if processed % eouEvery == 0, !latched {
                latched = true; eouCount += 1
                control.noteEOU()
            }
        }
        func reset() async {
            lock.lock(); defer { lock.unlock() }
            latched = false; resets += 1
        }
    }

    private func buf() -> AVAudioPCMBuffer {
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 160)!
        b.frameLength = 160
        return b
    }

    func testSecondEouFiresAfterStreamOverflowWithPendingReset() async {
        let control = ASRResetControl()
        let asr = FakeASR(control: control, eouEvery: 3)
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8))
        control.requestReset()                       // a reset is pending before any audio
        for _ in 0..<500 { cont.yield(PooledAudio(buf())) }       // overflow: the stream keeps only the newest 8
        cont.finish()
        await ASRLoop.run(stream: stream, asr: asr, control: control)
        XCTAssertLessThanOrEqual(asr.processed, 8)
        XCTAssertGreaterThanOrEqual(asr.resets, 1)
        XCTAssertFalse(control.hasPendingReset)

        // A second utterance on the same engine: EOU must fire again (i.e. the latch was cleared).
        let (s2, c2) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8))
        let before = asr.eouCount
        for _ in 0..<6 { c2.yield(PooledAudio(buf())) }
        c2.finish()
        await ASRLoop.run(stream: s2, asr: asr, control: control)
        XCTAssertGreaterThan(asr.eouCount, before, "second EOU must still fire")
    }

    func testResetAppliedImmediatelyAfterEouBeforeNextBuffer() async {
        let control = ASRResetControl()
        let asr = FakeASR(control: control, eouEvery: 2)
        let (stream, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8))
        for _ in 0..<8 { cont.yield(PooledAudio(buf())) }
        cont.finish()
        await ASRLoop.run(stream: stream, asr: asr, control: control)
        XCTAssertEqual(asr.eouCount, 4, "every second buffer ends an utterance because each EOU was reset at once")
        XCTAssertEqual(asr.resets, 4)
    }

    // MARK: Audio engine

    @MainActor
    func testStopPlaybackWithStoppedEngineDoesNotCrashAndBumpsEpoch() {
        let audio = SharedAudioEngine()
        audio.start()
        XCTAssertTrue(audio.engineIsRunning, "engine must start on device")
        audio.debugStopEngineAbruptly()
        let e0 = audio.playbackEpoch
        audio.stopPlayback()
        audio.stopPlayback()
        XCTAssertEqual(audio.playbackEpoch, e0 + 2)
        XCTAssertFalse(audio.isSpeaking)
        // Scheduling after a stop restarts the engine instead of raising.
        audio.scheduleTTSBuffer([Float](repeating: 0, count: 2400))
        XCTAssertTrue(audio.engineIsRunning)
        audio.stopPlayback()
        audio.stop()
    }

    @MainActor
    func testInputCaptureIsIdempotent() {
        let audio = SharedAudioEngine()
        audio.start()
        for _ in 0..<3 {
            audio.beginInputCapture(); audio.beginInputCapture()
            XCTAssertTrue(audio.isInputTapInstalled)
            audio.endInputCapture(); audio.endInputCapture()
            XCTAssertFalse(audio.isInputTapInstalled)
        }
        audio.beginInputCapture()
        XCTAssertTrue(audio.restartEngine(reason: "test"))
        XCTAssertTrue(audio.restartEngine(reason: "test"))
        XCTAssertTrue(audio.isInputTapInstalled)
        audio.stop()
    }

    @MainActor
    func testStalePlaybackCompletionIsIgnored() async throws {
        let audio = SharedAudioEngine()
        audio.start()
        guard audio.engineIsRunning else { throw XCTSkip("no audio hardware on this host") }
        audio.scheduleTTSBuffer([Float](repeating: 0, count: 24000))   // 1 s of silence (old epoch)
        audio.stopPlayback()
        // New buffer queued BEFORE the old buffer's completion can fire: the stale completion must not
        // decrement the new buffer's count nor flip isSpeaking.
        audio.scheduleTTSBuffer([Float](repeating: 0, count: 48000))   // 2 s
        XCTAssertEqual(audio.queuedBufferCount, 1)
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(audio.queuedBufferCount, 1, "stale completion corrupted the new buffer's counter")
        XCTAssertTrue(audio.isSpeaking)
        audio.stopPlayback()
        audio.stop()
    }

    func testPlaybackDurationScalesWithRate() {
        XCTAssertEqual(SharedAudioEngine.playbackDuration(frames: 24000, sampleRate: 24000, rate: 1.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(SharedAudioEngine.playbackDuration(frames: 24000, sampleRate: 24000, rate: 0.5), 2.0, accuracy: 1e-9)
        XCTAssertEqual(SharedAudioEngine.playbackDuration(frames: 24000, sampleRate: 24000, rate: 2.0), 0.5, accuracy: 1e-9)
    }

    @MainActor
    func testRecoverEngineRestartsStoppedEngine() {
        let audio = SharedAudioEngine()
        audio.start()
        guard audio.engineIsRunning else { return }
        audio.debugStopEngineAbruptly()
        XCTAssertFalse(audio.engineIsRunning)
        XCTAssertTrue(audio.recoverEngine(reason: "test"))
        XCTAssertTrue(audio.engineIsRunning)
        audio.stop()
    }

    func testBridgeContinuationAccessIsThreadSafe() {
        let bridge = AudioBridge()
        let (_, cont) = AsyncStream.makeStream(of: PooledAudio.self, bufferingPolicy: .bufferingNewest(8))
        let b = buf()
        DispatchQueue.concurrentPerform(iterations: 2000) { i in
            if i % 7 == 0 { bridge.inputContinuation = (i % 2 == 0) ? cont : nil }
            bridge.yieldInput(PooledAudio(b))
            bridge.isSpeaking = (i % 2 == 0)
        }
        bridge.inputContinuation = nil
    }
}
