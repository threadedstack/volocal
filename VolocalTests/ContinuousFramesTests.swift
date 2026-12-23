import XCTest
@testable import Volocal

@MainActor
private final class FakeEncoder: FrameEncoder {
    var isVisionLoaded = true
    var isGenerating = false
    var isInactive = false
    var visionPath: String? = "mmproj.gguf"
    var contextTokens = 4096
    private(set) var encoded: [UUID] = []
    private(set) var generatingDuringEncode = false
    func encodeFrame(_ image: VisionImage) async throws -> (ms: Double, tokens: Int) {
        if isGenerating || isInactive { generatingDuringEncode = true }
        encoded.append(image.id)
        return (5, 64)
    }
    var reloadDelayMs = 0
    private(set) var contextContinuous = false
    func setVisionContinuous(_ on: Bool) async throws {
        if reloadDelayMs > 0 { try? await Task.sleep(for: .milliseconds(reloadDelayMs)) }
        contextContinuous = on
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
        let enc = FakeEncoder(); enc.isGenerating = true
        let cf = make(enc)
        let a = frame(), b = frame(), c = frame()
        cf.received(a); cf.received(b); cf.received(c)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(enc.encoded.isEmpty, "nothing is encoded while a reply generates")
        enc.isGenerating = false
        await wait { enc.encoded.count == 1 }
        XCTAssertEqual(enc.encoded, [c.id])
        XCTAssertEqual(cf.stats.counters.captured, 3)
        XCTAssertEqual(cf.stats.counters.dropped, 2)
        XCTAssertEqual(cf.stats.counters.encoded, 1)
        XCTAssertTrue(cf.window.isEncoded(c.id))
        XCTAssertEqual(cf.tokensPerFrame, 64 + 2, "the measured tokens of the last encode (+2), not a constant")
        XCTAssertFalse(enc.generatingDuringEncode)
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
        XCTAssertEqual(cf.takeTurnFrames(merging: true).count, 3, "the merged message gets one selection over the whole span (4 frames, cap 3), not 3 + 3")
        XCTAssertEqual(cf.lastTurn?.frames, 3)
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

    // MARK: pre-decode pinning

    private func fillWindow(_ cf: ContinuousFrames, _ n: Int) -> [VisionImage] {
        (0..<n).map { _ in let f = frame(); cf.received(f); return f }
    }

    func testPinnedSelectionIsTheSameSetWhenNothingNewArrived() async {
        let cf = make(FakeEncoder())
        _ = fillWindow(cf, 5)
        let pinned = cf.preselect().map(\.id)
        XCTAssertEqual(pinned.count, 3)
        XCTAssertEqual(cf.pinnedIDs, pinned)
        XCTAssertEqual(cf.takeTurnFrames().map(\.id), pinned, "same span: the very same frames, so everything decoded ahead is reused")
        XCTAssertEqual(cf.lastPinMode, .same)
    }

    func testFramesCapturedWhileSpeakingKeepTheNewestAndTheFirstPinnedFrames() async {
        let cf = make(FakeEncoder())
        _ = fillWindow(cf, 5)
        let pinned = cf.preselect()
        let newer = fillWindow(cf, 2)                       // the user is still speaking: two more frames arrive
        let got = cf.takeTurnFrames()
        XCTAssertEqual(got.last?.id, newer.last?.id, "the newest frame is always included")
        XCTAssertEqual(got.dropLast().map(\.id), pinned.dropLast().map(\.id), "the pinned frames before it stay (the checkpoint before the last frame)")
        XCTAssertEqual(cf.lastPinMode, .newestSwapped)
    }

    /// The failure seen on the iPhone: the pre-decode pinned frames spread over the 10 s window; by the end of the utterance the
    /// oldest had aged out of it, and the pin was thrown away although the model state already held those frames.
    func testPinSurvivesTheOldestPinnedFrameAgingOutOfTheWindow() async {
        var t = 5000.0
        let cf = make(FakeEncoder()); cf.clock = { t }
        func f(_ age: Double) -> VisionImage { VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3]), capturedAt: t - age) }
        let a = f(9), b = f(5), c = f(1)
        [a, b, c].forEach { cf.received($0) }
        let pinned = cf.preselect()
        XCTAssertEqual(pinned.map(\.id), [a.id, b.id, c.id])
        t += 2.5                                            // the user speaks on; a is now older than the 10 s window
        let d = f(0.5)
        cf.received(d)
        XCTAssertFalse(cf.window.contains(a.id), "the oldest pinned frame has left the window")
        let got = cf.takeTurnFrames()
        XCTAssertEqual(cf.lastPinMode, .newestSwapped)
        XCTAssertEqual(got.map(\.id), [a.id, b.id, d.id], "the first pinned frames stay, the newest is the one captured while speaking")
    }

    func testWarmFinishedBeforeTheEndOfTheUtteranceWithTheSameFramesReusesThePin() async {
        var t = 7000.0
        let cf = make(FakeEncoder()); cf.clock = { t }
        func f(_ age: Double) -> VisionImage { VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3]), capturedAt: t - age) }
        let a = f(9), b = f(5), c = f(1)
        [a, b, c].forEach { cf.received($0) }
        let pinned = cf.preselect().map(\.id)
        t += 2.5                                            // no new frame: the selection over the span would now drop `a`
        let got = cf.takeTurnFrames()
        XCTAssertEqual(got.map(\.id), pinned, "the very frames that were decoded ahead")
        XCTAssertEqual(cf.lastPinMode, .same)
    }

    func testPinIsNotUsedAfterTwelveSecondsOrAMergeOrAReset() async {
        var t = 1000.0
        let cf = make(FakeEncoder()); cf.clock = { t }
        _ = fillWindow(cf, 4)
        let p = cf.preselect().map(\.id)
        t += 13
        _ = cf.takeTurnFrames()
        XCTAssertEqual(cf.lastPinMode, .fresh, "a pin older than 12 s is dropped")
        XCTAssertFalse(p.isEmpty)
        // a merge takes a fresh selection over the merged span
        let cf2 = make(FakeEncoder())
        _ = fillWindow(cf2, 4)
        _ = cf2.takeTurnFrames(); cf2.replyEnded(interrupted: true)
        _ = cf2.preselect()                                  // (nothing is pinned while a turn is open)
        _ = cf2.takeTurnFrames(merging: true)
        XCTAssertEqual(cf2.lastPinMode, .fresh)
        // a reset forgets the pin
        let cf3 = make(FakeEncoder())
        _ = fillWindow(cf3, 4)
        _ = cf3.preselect(); cf3.reset()
        XCTAssertNil(cf3.pinnedIDs)
        _ = cf3.takeTurnFrames()
        XCTAssertEqual(cf3.lastPinMode, .fresh)
    }

    func testFrameBudgetFollowsTheLoadedContext() {
        XCTAssertEqual(FrameWindow.budget(contextTokens: 4096), FrameWindow.imageBudget)
        XCTAssertEqual(FrameWindow.budget(contextTokens: 1024), 256)
        XCTAssertEqual(FrameWindow.budget(contextTokens: 512), 0)
    }

    func testTurnFramesFitAMemoryCappedContext() {
        let enc = FakeEncoder(); enc.contextTokens = 1024
        let cf = make(enc)
        for _ in 0..<30 { cf.received(frame()) }
        XCTAssertEqual(cf.takeTurnFrames().count, 256 / FrameWindow.defaultTokensPerFrame, "no more frames than the 1024-token context keeps (the fitter would collapse them to text)")
    }

    func testEveryFrameOfTheWindowStaysACacheHit() {
        // every frame of the window at the size a 512 px frame takes (200 tokens) must be resident at any embedding width (2048 on the 2B, 4096 on larger projectors).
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

    func testModeOnThenIntervalChangeStillReloadsTheContext() async {
        let enc = FakeEncoder(); enc.reloadDelayMs = 80
        let cf = ContinuousFrames(local: enc, camera: CameraService(observeSystem: false), llmMode: { .localOnly }, speechBusy: { false })
        var s = CameraSettings(); s.mode = .continuous; s.intervalMs = 500
        cf.apply(s)
        s.intervalMs = 200          // before the first transition reached setVisionContinuous
        cf.apply(s)
        await wait { enc.contextContinuous }
        XCTAssertTrue(enc.contextContinuous, "the larger context is in place while continuous is on")
        s.mode = .off; cf.apply(s)
        await wait { !enc.contextContinuous }
        XCTAssertFalse(enc.contextContinuous)
    }
}
