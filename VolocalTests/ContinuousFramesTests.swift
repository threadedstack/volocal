import XCTest
@testable import Volocal

@MainActor
private final class FakeEncoder: FrameEncoder {
    var isVisionLoaded = true
    var isInactive = false
    var isGenerating = false
    var visionPath: String? = "mmproj.gguf"
    var contextTokens = 4096
    private(set) var encoded: [UUID] = []
    private(set) var reloads = 0
    func ensureVisionLoaded() async -> Bool { reloads += 1; isVisionLoaded = true; return true }
    func encodeFrame(_ image: VisionImage) async throws -> (ms: Double, tokens: Int) {
        encoded.append(image.id)
        return (5, 64)
    }
}

// target: sim
@MainActor
final class ContinuousFramesTests: XCTestCase {
    private func make(_ enc: FakeEncoder) -> ContinuousFrames {
        let cf = ContinuousFrames(local: enc, camera: CameraService(observeSystem: false), llmMode: { .localOnly }, speechBusy: { false })
        cf.activateForTests()
        return cf
    }
    private func frame() -> VisionImage { VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3])) }
    private func wait(_ cond: () -> Bool) async {
        for _ in 0..<100 where !cond() { try? await Task.sleep(for: .milliseconds(20)) }
    }

    func testNewestFrameWinsAndDropsAreCounted() async {
        let enc = FakeEncoder(); enc.isInactive = true
        let cf = make(enc)
        let a = frame(), b = frame(), c = frame()
        cf.received(a); cf.received(b); cf.received(c)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(enc.encoded.isEmpty)
        enc.isInactive = false
        await wait { enc.encoded.count == 1 }
        XCTAssertEqual(enc.encoded, [c.id])
        XCTAssertEqual(cf.stats.counters.captured, 3)
        XCTAssertEqual(cf.stats.counters.dropped, 2)
        XCTAssertEqual(cf.stats.counters.encoded, 1)
        XCTAssertTrue(cf.window.isEncoded(c.id))
        XCTAssertEqual(cf.tokensPerFrame, 64 + 2, "the measured tokens of the last encode (+2), not a constant")
    }

    func testNoEncodeWhileTheModelIsBusyAndFramesAreDropped() async {
        var busy = true
        let enc = FakeEncoder()
        let cam = CameraService(observeSystem: false)
        let cf = ContinuousFrames(local: enc, camera: cam, llmMode: { .localOnly }, speechBusy: { false }, decodeBusy: { busy })
        cf.activateForTests()
        var st = CameraSettings(); st.mode = .continuous
        cf.apply(st)
        await wait { cam.onFrame != nil }
        XCTAssertTrue(cam.wantsFrame(), "capture stays on while the model decodes: frames are dropped, not missed")
        let a = frame(), b = frame()
        cf.received(a); cf.received(b)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(enc.encoded.isEmpty, "no encode while a decode has the GPU")
        XCTAssertFalse(cf.isEncoding)
        busy = false
        await wait { enc.encoded.count == 1 }
        XCTAssertEqual(enc.encoded, [b.id], "the newest frame wins")
        XCTAssertEqual(cf.stats.counters.dropped, 1)
        XCTAssertFalse(cf.isEncoding)
    }

    func testAFrameWaitingForSpeechIsDroppedNotEncodedAfterIt() async {
        var speaking = true
        let enc = FakeEncoder()
        let cf = ContinuousFrames(local: enc, camera: CameraService(observeSystem: false), llmMode: { .localOnly }, speechBusy: { speaking })
        cf.activateForTests()
        cf.received(frame())
        await wait { cf.encodeLoopIdle }
        XCTAssertTrue(cf.encodeLoopIdle)
        speaking = false
        await Task.yield()
        XCTAssertTrue(enc.encoded.isEmpty, "the frame that met the speech is gone, not encoded after it")
        XCTAssertEqual(cf.stats.counters.dropped, 1)
        XCTAssertFalse(cf.isEncoding)
    }

    func testOnlyTheFrameTheEncoderTakesIsConverted() async {
        let enc = FakeEncoder(); enc.isInactive = true
        let cf = make(enc)
        var converted: [Int] = []
        func frame(_ n: Int) -> CapturedFrame { CapturedFrame(sequence: n) { converted.append(n); return VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3])) } }
        cf.receivedFrame(frame(1)); cf.receivedFrame(frame(2)); cf.receivedFrame(frame(3))
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(converted.isEmpty, "nothing is converted while the encoder cannot take a frame")
        enc.isInactive = false
        await wait { enc.encoded.count == 1 }
        XCTAssertEqual(converted, [3], "newest wins: only the frame the encoder took was converted")
        XCTAssertEqual(cf.stats.counters.captured, 3)
        XCTAssertEqual(cf.stats.counters.dropped, 2)
        XCTAssertEqual(cf.window.count, 1)
    }

    func testAFrameConvertedAcrossASceneChangeIsNotAdmitted() async {
        let enc = FakeEncoder()
        let cf = make(enc)
        var release: CheckedContinuation<Void, Never>?
        let started = expectation(description: "conversion started")
        let frame = CapturedFrame(sequence: 1) {
            started.fulfill()
            await withCheckedContinuation { release = $0 }
            return VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3]))
        }
        cf.receivedFrame(frame)
        await fulfillment(of: [started], timeout: 5)
        cf.clearWindow()               // the camera changed while the frame was being converted
        release?.resume()
        await wait { cf.encodeLoopIdle }
        XCTAssertEqual(cf.window.count, 0)
        XCTAssertTrue(enc.encoded.isEmpty)
    }

    func testAProjectorFreedByAMemoryWarningIsReloadedBeforeTheNextEncode() async {
        let enc = FakeEncoder(); enc.isVisionLoaded = false
        let cf = make(enc)
        let a = frame()
        cf.received(a)
        await wait { enc.encoded.count == 1 }
        XCTAssertEqual(enc.reloads, 1)
        XCTAssertEqual(enc.encoded, [a.id], "the frame is encoded once the projector is back")
    }

    func testTurnTakesOnlyEncodedFramesAndTheNewestPendingOne() {
        var w = FrameWindow()
        let imgs = (0..<5).map { _ in VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3])) }
        for i in imgs { w.add(i, now: ProcessInfo.processInfo.systemUptime) }
        w.markEncoded(imgs[0].id); w.markEncoded(imgs[2].id)       // 1 and 3 never got encoded; 4 (the newest) is still pending
        let got = w.select(since: 0, tokensPerFrame: 100, budget: 1000, encodedOnly: true).map(\.id)
        XCTAssertEqual(Set(got), Set([imgs[0].id, imgs[2].id, imgs[4].id]), "unencoded frames other than the newest are left out, never encoded on the turn path")
        XCTAssertEqual(w.select(since: 0, tokensPerFrame: 100, budget: 1000).count, 5, "(without the filter all 5 are within the budget)")
    }

    func testNoEncodeWhileInactive() async {
        let enc = FakeEncoder(); enc.isInactive = true
        let cf = make(enc)
        cf.received(frame())
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(enc.encoded.isEmpty)
        enc.isInactive = false
        await wait { !enc.encoded.isEmpty }
        XCTAssertEqual(enc.encoded.count, 1)
    }

    func testTurnTakesTheFramesOfTheWindow() async {
        let enc = FakeEncoder()
        let cf = make(enc)
        for _ in 0..<3 { cf.received(frame()); try? await Task.sleep(for: .milliseconds(30)) }
        await wait { cf.stats.counters.encoded + cf.stats.counters.dropped == 3 }
        XCTAssertEqual(cf.takeTurnFrames().count, 3)
        XCTAssertEqual(cf.lastTurn?.frames, 3)
        cf.replyEnded()
        XCTAssertTrue(cf.takeTurnFrames().isEmpty, "frames before the previous reply's end are not sent again")
    }

    func testMergedTurnReselectsOverTheWholeSpan() async {
        let enc = FakeEncoder()
        let cf = make(enc)
        for _ in 0..<3 { cf.received(frame()); try? await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(cf.takeTurnFrames().count, 3)
        cf.replyEnded(interrupted: true)       // the user's next words cut the turn before any reply
        cf.received(frame())
        XCTAssertEqual(cf.takeTurnFrames(merging: true).count, 4, "the merged message gets one selection over the whole span (4 frames, all within the budget), not 3 + 1 again")
        XCTAssertEqual(cf.lastTurn?.frames, 4)
    }

    func testTurnAfterACutReplyGetsOnlyNewFrames() async {
        let enc = FakeEncoder()
        let cf = make(enc)
        for _ in 0..<3 { cf.received(frame()); try? await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(cf.takeTurnFrames().count, 3)
        cf.replyEnded(interrupted: true)       // a reply was already in the history
        XCTAssertTrue(cf.takeTurnFrames().isEmpty)
        cf.received(frame())
        XCTAssertEqual(cf.takeTurnFrames().count, 1, "frames captured after the cut turn's take are new")
    }

    func testResetForgetsThePreviousTurn() async {
        let enc = FakeEncoder()
        let cf = make(enc)
        cf.received(frame())
        _ = cf.takeTurnFrames(); cf.replyEnded()
        cf.reset()
        XCTAssertNil(cf.lastTurn)
        XCTAssertEqual(cf.takeTurnFrames().count, 1, "after a reset the window is available again")
    }

    func testMergingAnInterruptedMessageReplacesItsFramesInsteadOfAddingThem() {
        let a = frame(), b = frame(), c = frame()
        var h: [ConversationMessage] = []
        h.appendUserMessage("what", images: [a, b], frameCount: 2)
        h.appendUserMessage("do you see", images: [a, b, c], frameCount: 3)
        XCTAssertEqual(h.count, 1)
        XCTAssertEqual(h[0].text, "what do you see")
        XCTAssertEqual(h[0].images.map(\.id), [a.id, b.id, c.id], "the span's frames, each once")
        XCTAssertEqual(h[0].frameCount, 3)
        // an attached image survives, in front of the frames
        let att = frame()
        var g: [ConversationMessage] = []
        g.appendUserMessage("look", images: [att, a], frameCount: 1)
        g.appendUserMessage("here", images: [a, b], frameCount: 2)
        XCTAssertEqual(g[0].images.map(\.id), [att.id, a.id, b.id])
        XCTAssertEqual(g[0].frameCount, 2)
    }

    // MARK: rolling decoded state

    /// Captures a frame at `age` seconds before the test clock and waits for it to be encoded.
    private func capture(_ cf: ContinuousFrames, _ enc: FakeEncoder, now: Double, age: Double = 0) async -> VisionImage {
        let f = VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3]), capturedAt: now - age)
        let before = enc.encoded.count
        cf.received(f)
        await wait { enc.encoded.count > before && cf.window.isEncoded(f.id) }
        return f
    }

    func testRollTakesInOneEncodedFrameAtATimeAndStopsOneShortOfTheTurnsFrames() async {
        let t = 100.0
        let enc = FakeEncoder(); enc.contextTokens = 966   // image budget 198 = 3 frames of 66 tokens
        let cf = make(enc); cf.clock = { t }
        XCTAssertNil(cf.nextRoll(key: 1), "no frame yet")
        let a = await capture(cf, enc, now: t, age: 4)
        XCTAssertEqual(cf.nextRoll(key: 1)?.next.id, a.id)
        cf.commitRoll(a, key: 1)
        let b = await capture(cf, enc, now: t, age: 2)
        let step = cf.nextRoll(key: 1)
        XCTAssertEqual(step?.next.id, b.id)
        XCTAssertEqual(step?.rolled.map(\.id), [a.id])
        cf.commitRoll(b, key: 1)
        _ = await capture(cf, enc, now: t)
        XCTAssertNil(cf.nextRoll(key: 1), "a turn carries 3 frames: the state holds 2, the turn adds the newest")
    }

    func testTurnCarriesTheRolledFramesAndTheNewestOne() async {
        let t = 100.0
        let enc = FakeEncoder(); let cf = make(enc); cf.clock = { t }
        let a = await capture(cf, enc, now: t, age: 6), b = await capture(cf, enc, now: t, age: 4)
        cf.commitRoll(a, key: 7); _ = cf.nextRoll(key: 7)   // (key 7 starts the state)
        cf.commitRoll(a, key: 7); cf.commitRoll(b, key: 7)
        XCTAssertEqual(cf.rolled.map(\.id), [a.id, b.id])
        XCTAssertEqual(cf.takeTurnFrames(rollKey: 7).map(\.id), [a.id, b.id], "nothing newer: exactly the decoded frames")
        XCTAssertEqual(cf.lastPinMode, .same)
        cf.replyEnded(); cf.reset()
        let c = await capture(cf, enc, now: t, age: 1)
        let got = cf.takeTurnFrames(rollKey: 7).map(\.id)
        XCTAssertEqual(cf.lastPinMode, .fresh, "a reset empties the state")
        XCTAssertTrue(got.contains(c.id))
    }

    func testNewestFrameIsAddedToTheRolledOnes() async {
        let t = 100.0
        let enc = FakeEncoder(); let cf = make(enc); cf.clock = { t }
        let a = await capture(cf, enc, now: t, age: 6)
        _ = cf.nextRoll(key: 3); cf.commitRoll(a, key: 3)
        let b = await capture(cf, enc, now: t, age: 3), c = await capture(cf, enc, now: t, age: 1)
        XCTAssertEqual(cf.takeTurnFrames(rollKey: 3).map(\.id), [a.id, c.id], "the decoded frame and the newest; b was never decoded")
        XCTAssertEqual(cf.lastPinMode, .newestSwapped)
        XCTAssertFalse(cf.rolled.isEmpty); _ = b
    }

    func testAnotherKeyAMergeOrAnAgedOutFrameStartsTheStateOver() async {
        var t = 100.0
        let enc = FakeEncoder(); let cf = make(enc); cf.clock = { t }
        let a = await capture(cf, enc, now: t, age: 1)
        _ = cf.nextRoll(key: 1); cf.commitRoll(a, key: 1)
        XCTAssertEqual(cf.nextRoll(key: 2)?.rolled.count, 0, "the history changed: nothing carries over")
        _ = cf.takeTurnFrames(rollKey: 1)
        XCTAssertEqual(cf.lastPinMode, .fresh, "a different key is not the state")
        // an aged-out oldest frame
        let cf2 = make(enc); cf2.clock = { t }
        let x = await capture(cf2, enc, now: t, age: 1)
        _ = cf2.nextRoll(key: 1); cf2.commitRoll(x, key: 1)
        t += 11
        let y = await capture(cf2, enc, now: t)
        let step = cf2.nextRoll(key: 1)
        XCTAssertEqual(step?.rolled.count, 0, "the oldest rolled frame left the 10 s window, and no other is recent")
        XCTAssertEqual(step?.restart, true)
        XCTAssertEqual(step?.next.id, y.id)
        XCTAssertEqual(cf2.rolled.map(\.id), [x.id], "the old state stays in use until its replacement is decoded")
        cf2.commitRoll(y, key: 1, rebuiltOn: [])
        XCTAssertEqual(cf2.rolled.map(\.id), [y.id])
        // a merge selects over the merged span
        let cf3 = make(enc); cf3.clock = { t }
        let z = await capture(cf3, enc, now: t, age: 1)
        _ = cf3.nextRoll(key: 1); cf3.commitRoll(z, key: 1)
        _ = cf3.takeTurnFrames(rollKey: 1); cf3.replyEnded(interrupted: true)
        XCTAssertNil(cf3.nextRoll(key: 1), "no rolling while a turn is open")
        _ = cf3.takeTurnFrames(merging: true, rollKey: 1)
        XCTAssertEqual(cf3.lastPinMode, .fresh)
    }

    func testRebuiltStateKeepsItsFramesOfTheWindowsNewerHalf() async {
        var t = 100.0
        let enc = FakeEncoder(); let cf = make(enc); cf.clock = { t }
        var rolled: [VisionImage] = []
        for at in [100.0, 104, 107, 109] {                   // one frame decoded into the state at each of these times
            t = at
            let f = await capture(cf, enc, now: t)
            XCTAssertEqual(cf.nextRoll(key: 1)?.next.id, f.id)
            cf.commitRoll(f, key: 1); rolled.append(f)
        }
        t = 111                                              // the first frame is 11 s old
        let e = await capture(cf, enc, now: t)
        let step = cf.nextRoll(key: 1)
        XCTAssertEqual(step?.restart, true)
        XCTAssertEqual(step?.rolled.map(\.id), [rolled[2].id, rolled[3].id], "the frames of the last 5 s stay")
        XCTAssertEqual(step?.next.id, e.id)
        cf.commitRoll(e, key: 1, rebuiltOn: step?.rolled)
        XCTAssertEqual(cf.takeTurnFrames(rollKey: 1).map(\.id), [rolled[2].id, rolled[3].id, e.id], "a turn right after the rebuild sees what changed")
        XCTAssertEqual(cf.lastPinMode, .same)
    }

    func testRebuildKeepsTheFramesThatDecodeBeforeASecondFrameArrives() async {
        // Frames every second; `stepSeconds`: what each one-frame step takes; `age`: how long ago the next frame was captured
        // when the rebuild starts at t = 111. Returns the frames the rebuild keeps, and the three of the window's newer half.
        func kept(stepSeconds: Double, age: Double) async -> (kept: [UUID]?, recent: [UUID]) {
            var t = 100.0
            let enc = FakeEncoder(); let cf = make(enc); cf.clock = { t }
            cf.activateForTests(intervalMs: 1000)
            var ids: [UUID] = []
            for at in [100.0, 107, 108, 109] {
                t = at
                let f = await capture(cf, enc, now: t)
                _ = cf.nextRoll(key: 1)
                t += stepSeconds
                cf.commitRoll(f, key: 1); ids.append(f.id)
            }
            t = 111
            _ = await capture(cf, enc, now: t, age: age)
            return (cf.nextRoll(key: 1)?.rolled.map(\.id), Array(ids.dropFirst()))
        }
        let slow = await kept(stepSeconds: 0.8, age: 0)      // 2 s until the second arrival: two frames decode, one kept and the next
        XCTAssertEqual(slow.kept, [slow.recent[2]], "a longer rebuild would still be decoding when the second frame arrives")
        let fast = await kept(stepSeconds: 0.3, age: 0)      // six frames decode in 2 s: all 3 of the newer half
        XCTAssertEqual(fast.kept, fast.recent)
        let late = await kept(stepSeconds: 0.3, age: 1.3)    // the next frame waited 1.3 s for the encoder: 0.7 s left, two frames
        XCTAssertEqual(late.kept, [late.recent[2]])
    }

    func testTurnReusesRolledFramesThatAgedOutOfTheWindow() async {
        var t = 100.0
        let enc = FakeEncoder(); let cf = make(enc); cf.clock = { t }
        let a = await capture(cf, enc, now: t, age: 1)
        _ = cf.nextRoll(key: 5); cf.commitRoll(a, key: 5)
        t += 15                                              // idle: the rolled frame is older than the window now
        let b = await capture(cf, enc, now: t)
        XCTAssertEqual(cf.takeTurnFrames(rollKey: 5).map(\.id), [a.id, b.id], "the decoded frame is reused, the newest is added")
        XCTAssertEqual(cf.lastPinMode, .newestSwapped)
    }

    func testNoFrameIsConvertedWhileAReplyIsUnderWay() async {
        var busy = false
        let cam = CameraService(observeSystem: false)
        let cf = ContinuousFrames(local: FakeEncoder(), camera: cam, llmMode: { .localOnly }, speechBusy: { busy })
        var s = CameraSettings(); s.mode = .continuous
        cf.apply(s)
        await wait { cam.onFrame != nil }
        XCTAssertTrue(cam.wantsFrame())
        busy = true
        XCTAssertFalse(cam.wantsFrame(), "a frame captured during the reply is never used by a turn: it is not converted")
    }

    func testFrameBudgetFollowsTheLoadedContext() {
        XCTAssertEqual(FrameWindow.budget(contextTokens: 4096), FrameWindow.imageBudget)
        XCTAssertEqual(FrameWindow.budget(contextTokens: 1024), 256)
        XCTAssertEqual(FrameWindow.budget(contextTokens: 512), 0)
    }

    func testTurnFramesFitAMemoryCappedContext() async {
        let enc = FakeEncoder(); enc.contextTokens = 1024
        let cf = make(enc)
        cf.clock = { 100 }
        for i in 0..<8 { _ = await capture(cf, enc, now: 100, age: Double(8 - i) * 0.5) }
        XCTAssertEqual(cf.takeTurnFrames().count, 256 / cf.tokensPerFrame, "no more frames than the 1024-token context keeps (the fitter would collapse them to text)")
    }

    func testEveryFrameOfTheWindowStaysACacheHit() {
        // every frame of the window at the size a 256 px frame takes (64 tokens plus its 2 begin/end tokens) must be resident at any embedding width (2048 on the 2B, 4096 on larger projectors).
        for nEmbd in [2048, 4096] {
            var cache = BoundedCache<Int>(maxCount: VisionContext.cacheMaxCount, maxBytes: VisionContext.cacheMaxBytes(nEmbd: nEmbd)) { $0 }
            var w = FrameWindow()
            let frameBytes = VisionContext.cacheFrameTokens * nEmbd * MemoryLayout<Float>.size
            for i in 0..<FrameWindow.maxFrames {
                let f = VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3]), capturedAt: 100 + Double(i) * 0.05)
                w.add(f, now: 106)
                cache.set(f.id.uuidString, frameBytes)
            }
            XCTAssertEqual(cache.count, FrameWindow.maxFrames, "n_embd \(nEmbd): the whole window stays resident")
            for f in w.select(since: 0, now: 106, tokensPerFrame: 66) { XCTAssertNotNil(cache[f.id.uuidString], "selected frame must be cached") }
        }
        // Past the bound the oldest goes first.
        let frameBytes = 64 * 2048 * MemoryLayout<Float>.size
        var small = BoundedCache<Int>(maxCount: 128, maxBytes: 3 * frameBytes) { $0 }
        for i in 0..<5 { small.set("k\(i)", frameBytes) }
        XCTAssertNil(small["k0"]); XCTAssertNotNil(small["k4"]); XCTAssertEqual(small.count, 3)
    }
}
