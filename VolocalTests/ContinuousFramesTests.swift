import XCTest
@testable import Volocal

@MainActor
private final class FakeEncoder: FrameEncoder {
    var isVisionLoaded = true
    var isGenerating = false
    var isInactive = false
    var visionPath: String? = "mmproj.gguf"
    private(set) var encoded: [UUID] = []
    private(set) var generatingDuringEncode = false
    func encodeFrame(_ image: VisionImage) async throws -> (ms: Double, tokens: Int) {
        if isGenerating || isInactive { generatingDuringEncode = true }
        encoded.append(image.id)
        return (5, 64)
    }
    func setVisionContinuous(_ on: Bool) async throws {}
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
        XCTAssertEqual(cf.tokensPerFrame, 66)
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

    func testEveryFrameOfTheWindowStaysACacheHit() {
        // 120 frames of 64 tokens x 2048 floats each (the Qwen3.5 2B projector) must all be resident, within the byte bound.
        var cache = BoundedCache<Int>(maxCount: VisionContext.cacheMaxCount, maxBytes: VisionContext.cacheMaxBytes) { $0 }
        var w = FrameWindow()
        let frameBytes = 64 * 2048 * MemoryLayout<Float>.size
        for i in 0..<FrameWindow.maxFrames {
            let f = VisionImage(width: 1, height: 1, rgb: Data([1, 2, 3]), capturedAt: 100 + Double(i) * 0.05)
            w.add(f, now: 106)
            cache.set(f.id.uuidString, frameBytes)
        }
        XCTAssertLessThanOrEqual(cache.bytes, VisionContext.cacheMaxBytes)
        XCTAssertLessThan(Double(cache.bytes) / 1_048_576, 90)
        let selected = w.select(since: 0, now: 106, tokensPerFrame: 66)
        XCTAssertEqual(selected.count, 15)
        for f in selected { XCTAssertNotNil(cache[f.id.uuidString], "selected frame must be cached") }
        // Past the bound the oldest goes first.
        var small = BoundedCache<Int>(maxCount: 128, maxBytes: 3 * frameBytes) { $0 }
        for i in 0..<5 { small.set("k\(i)", frameBytes) }
        XCTAssertNil(small["k0"]); XCTAssertNotNil(small["k4"]); XCTAssertEqual(small.count, 3)
    }
}
