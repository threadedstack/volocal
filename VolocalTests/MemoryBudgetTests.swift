import XCTest
@testable import Volocal

/// Tests mutate process-global providers; XCTest runs methods of a class serially, and tearDown restores state.
final class MemoryBudgetTests: XCTestCase {
    override func tearDown() {
        MemoryBudget.footprintProvider = MemoryBudget.systemFootprint
        MemoryBudget.availableProvider = MemoryBudget.systemAvailable
        MemoryBudget.resetDeltas()
        super.tearDown()
    }

    func testCeilingIsFootprintPlusAvailable() {
        XCTAssertEqual(MemoryBudget.ceiling(footprint: 500_000_000, available: 2_000_000_000), 2_500_000_000)
    }

    func testCeilingFallsBackWhenAvailableUnknown() {
        XCTAssertEqual(MemoryBudget.ceiling(footprint: 500_000_000, available: 0), MemoryBudget.coldFallbackCeilingBytes)
    }

    func testCeilingUsesInjectedProviders() {
        MemoryBudget.footprintProvider = { 100 }
        MemoryBudget.availableProvider = { 900 }
        XCTAssertEqual(MemoryBudget.ceiling(), 1000)
    }

    func testSystemFootprintIsPlausible() {
        let fp = MemoryBudget.systemFootprint()
        XCTAssertGreaterThan(fp, 10_000_000)
        XCTAssertLessThan(fp, ProcessInfo.processInfo.physicalMemory)
        XCTAssertGreaterThan(MemoryBudget.systemAvailable(), 0)
    }

    func testRecordDeltaClampsNegative() {
        MemoryBudget.recordDelta("a", before: 100, after: 350)
        MemoryBudget.recordDelta("b", before: 500, after: 400)
        XCTAssertEqual(MemoryBudget.componentDeltas["a"], 250)
        XCTAssertEqual(MemoryBudget.componentDeltas["b"], 0)
    }

    func testMeasureRecordsDelta() async {
        var fp: UInt64 = 1000
        MemoryBudget.footprintProvider = { fp }
        await MemoryBudget.measure("load") { fp = 5000 }
        XCTAssertEqual(MemoryBudget.componentDeltas["load"], 4000)
    }

    func testPeakSamplerKeepsHighWaterMark() async throws {
        let values = LockedValues([10, 50, 30, 20])
        let sampler = MemoryBudget.PeakSampler(intervalMs: 10) { values.next() }
        sampler.start()
        try await Task.sleep(for: .milliseconds(150))
        let peak = sampler.stop()
        XCTAssertEqual(peak, 50)
        XCTAssertGreaterThanOrEqual(sampler.sampleCount, 4)
        XCTAssertFalse(sampler.isRunning)
    }

    func testPeakSamplerRealProviderRisesWithAllocation() async throws {
        let sampler = MemoryBudget.PeakSampler(intervalMs: 20)
        sampler.start()
        let before = sampler.peak
        let size = 64 * 1024 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
        defer { buf.deallocate() }
        // Non-zero write to every page so the pages are really resident (not zero-fill-on-demand).
        for i in stride(from: 0, to: size, by: 4096) { buf.storeBytes(of: UInt8(((i / 4096) & 0xff) | 1), toByteOffset: i, as: UInt8.self) }
        try await Task.sleep(for: .milliseconds(100))
        let peak = sampler.stop()
        XCTAssertGreaterThan(peak, before + 32 * 1024 * 1024)
        XCTAssertEqual(buf.load(fromByteOffset: 4096, as: UInt8.self), 1)
    }

    func testPeakSamplerRestartResetsPeak() async throws {
        let box = LockedValues([900, 900])
        let sampler = MemoryBudget.PeakSampler(intervalMs: 10) { box.next() }
        sampler.start()
        XCTAssertEqual(sampler.stop(), 900)
        let low = LockedValues([5])
        let second = MemoryBudget.PeakSampler(intervalMs: 10) { low.next() }
        second.start()
        XCTAssertEqual(second.stop(), 5)
        // Same instance restarted: peak must not carry over.
        let seq = LockedValues([700, 700, 7])
        let reused = MemoryBudget.PeakSampler(intervalMs: 1000) { seq.next() }
        reused.start(); _ = reused.stop()
        XCTAssertEqual(reused.peak, 700)
        let seq2 = LockedValues([3])
        let reused2 = MemoryBudget.PeakSampler(intervalMs: 1000) { seq2.next() }
        reused2.start(); _ = reused2.stop()
        XCTAssertEqual(reused2.peak, 3)
        XCTAssertEqual(reused2.sampleCount, 2)
    }

    func testPeakSamplerStartTwiceDoesNotDoubleStart() {
        let sampler = MemoryBudget.PeakSampler(intervalMs: 1000) { 1 }
        sampler.start(); sampler.start()
        XCTAssertEqual(sampler.sampleCount, 1)
        sampler.stop()
        XCTAssertFalse(sampler.isRunning)
    }

    func testMeasureRecordsDeltaWhenBodyThrows() async {
        struct Boom: Error {}
        var fp: UInt64 = 100
        MemoryBudget.footprintProvider = { fp }
        do { try await MemoryBudget.measure("bad") { fp = 400; throw Boom() } } catch {}
        XCTAssertEqual(MemoryBudget.componentDeltas["bad"], 300)
    }

    func testBootPeakGate() {
        XCTAssertTrue(MemoryBudget.bootPeakPasses(peak: 850, ceiling: 1000))
        XCTAssertFalse(MemoryBudget.bootPeakPasses(peak: 851, ceiling: 1000))
        XCTAssertFalse(MemoryBudget.bootPeakPasses(peak: 1, ceiling: 0))
    }

    func testBootOrderTrackingAndCoreMLFirst() async {
        MemoryBudget.resetDeltas()
        for c in ["stt", "tts", "llm"] { await MemoryBudget.measure(c) {} }
        XCTAssertEqual(MemoryBudget.bootOrder, ["stt", "tts", "llm"])
        XCTAssertTrue(MemoryBudget.coreMLFirst(MemoryBudget.bootOrder))
        XCTAssertFalse(MemoryBudget.coreMLFirst(["stt", "llm", "tts"]))
        XCTAssertFalse(MemoryBudget.coreMLFirst(["llm", "stt", "tts"]))
        XCTAssertTrue(MemoryBudget.coreMLFirst(["tts", "stt"]))
        XCTAssertFalse(MemoryBudget.coreMLFirst(["stt"]))
        XCTAssertEqual(MemoryBudget.snapshot()["coreMLFirst"] as? Bool, true)
        MemoryBudget.resetDeltas()
    }

    func testEntitledMatchesSignedBinary() {
        // The test host is the app, signed with project.yml entitlements (A00).
        XCTAssertTrue(MemoryBudget.entitled)
    }

    func testSnapshotKeys() {
        let s = MemoryBudget.snapshot()
        for k in ["footprintMB", "availableMB", "ceilingMB", "entitled", "components", "bootPeakMB", "llmModelSizeMB", "noLLMCeilingMB", "bootPeakPass"] {
            XCTAssertNotNil(s[k], k)
        }
    }
}

private final class LockedValues: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64]
    private var last: UInt64
    init(_ v: [UInt64]) { values = v; last = v.last ?? 0 }
    func next() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        if values.isEmpty { return last }
        return values.removeFirst()
    }
}
