import XCTest
@testable import Volocal

// target: sim
final class ContextSizingTests: XCTestCase {
    private let mb: UInt64 = 1_048_576
    /// A synthetic hybrid geometry with Volocal v4's shape (25 blocks): 6 attention layers, 2 KV heads, head 256 (12 KiB of f16 KV per token), trained for 262144.
    private var qwen: ModelGeometry {
        ModelGeometry(arch: "qwen35", nLayer: 25, nEmbd: 2048, attnLayers: 6, kvHeads: 2, keyLength: 256, valueLength: 256,
                      nVocab: 248320, recurrentBytes: 21_323_776, contextLength: 262_144)
    }
    /// Llama 3.2 1B: 16 attention layers, 8 KV heads, head 64 (32 KiB per token), trained for 131072.
    private var llama: ModelGeometry {
        ModelGeometry(arch: "llama", nLayer: 16, nEmbd: 2048, attnLayers: 16, kvHeads: 8, keyLength: 64, valueLength: 64,
                      nVocab: 128256, recurrentBytes: 0, contextLength: 131_072)
    }

    private let limit: UInt64 = 4096 * 1_048_576   // the iPhone 13 Pro Max's jetsam limit
    private func auto(_ g: ModelGeometry, trained: Int, weights: UInt64, anchor: Double? = nil, reserve: UInt64 = 0, limit: UInt64? = nil) -> Int {
        ContextSizing.automatic(geometry: g, trained: trained, weightsBytes: weights, params: ContextInitParams(), anchorMB: anchor,
                                reserveBytes: reserve, limitBytes: limit ?? self.limit)
    }

    func testFewAttentionLayersMakeALongContextCheap() {
        let q = auto(qwen, trained: 262_144, weights: 1_300 * mb, anchor: 97)
        let l = auto(llama, trained: 131_072, weights: 1_300 * mb)
        XCTAssertGreaterThan(q, 2 * l, "the same room holds far more tokens of the hybrid model")
        XCTAssertEqual(q % 256, 0)
    }

    func testDefaultModelWithItsProjectorLandsOnTheMeasuredPoint() throws {
        // Volocal v4 measured on the phone: 36864 tokens with every model and the projector up was the largest size at which it kept the voice
        // model in memory while speaking with the camera on (47872 paged all the time). Volocal v5 (165 MB smaller weights, anchor 123.2 MB):
        // 36864, the one size whose reload after a background unload stayed inside the 3 s budget every time it was measured (2124 ms; 45056 took
        // 2826 ms alone and 3323 ms in D05, 50432 took 3450 ms and failed the full-window baseline with a second context), the headroom re-derived
        // there (ContextSizing.headroomBytes, docs/ai/evidence/V5SWITCH/).
        // The inputs the app passes for the default model: the catalog's file size and projector (plus the encoder buffer) and its measured anchor.
        let e = try XCTUnwrap(ModelCatalog.bundled.entries.first { $0.hfFilename == "volocal-v5-Q4_K_S.gguf" })
        let projector = try XCTUnwrap(e.mmproj).sizeBytes
        let n = auto(try XCTUnwrap(e.geometry), trained: try XCTUnwrap(try XCTUnwrap(e.geometry).contextLength), weights: UInt64(e.sizeBytes),
                     anchor: e.measuredLoadMB, reserve: UInt64(projector) + MemoryEstimator.visionEncoderBufferBytes)
        XCTAssertEqual(Double(n), 36_864, accuracy: Double(ContextSizing.granularity))
    }

    func testABiggerLimitGivesABiggerContext() {
        XCTAssertGreaterThan(auto(qwen, trained: 262_144, weights: 1_256 * mb, anchor: 97, limit: 6144 * mb),
                             auto(qwen, trained: 262_144, weights: 1_256 * mb, anchor: 97), "a bigger limit gives a bigger context")
    }

    func testNeverAboveTheTrainedLengthAndNeverBelowOnePaddingUnit() {
        XCTAssertEqual(auto(qwen, trained: 8192, weights: 1_300 * mb), 8192)
        XCTAssertEqual(auto(llama, trained: 131_072, weights: 3_000 * mb), ContextSizing.granularity, "no room: one padding unit")
        XCTAssertEqual(auto(llama, trained: 1024, weights: 800 * mb), 1024, "a model trained for less")
    }

    func testReservedBytesShrinkTheContext() {
        XCTAssertGreaterThan(auto(llama, trained: 131_072, weights: 800 * mb), auto(llama, trained: 131_072, weights: 800 * mb, reserve: 700 * mb))
    }

    func testUserValueWinsButNeverPastTheTrainedLength() {
        XCTAssertEqual(ContextSizing.effective(userValue: 0, automatic: 20_480, trained: 40_960), 20_480)
        XCTAssertEqual(ContextSizing.effective(userValue: 30_000, automatic: 20_480, trained: 40_960), 30_000, "above what fits: allowed")
        XCTAssertEqual(ContextSizing.effective(userValue: 99_999, automatic: 20_480, trained: 40_960), 40_960)
    }

    func testGeometryReadsTheTrainedLength() {
        let g = ModelGeometry.build(arch: "qwen3", values: ["qwen3.block_count": [28], "qwen3.embedding_length": [2048], "qwen3.attention.head_count": [16],
                                                            "qwen3.attention.head_count_kv": [8], "qwen3.context_length": [40960]], nVocab: 151_936)
        XCTAssertEqual(g?.contextLength, 40_960)
    }
}

// target: sim
final class WarningSheddingTests: XCTestCase {
    private let mb: UInt64 = 1_048_576
    private func cks() -> [WarningShedding.Checkpoint] {
        [.init(kind: .system, tokens: 253, bytes: 56 * mb), .init(kind: .rolling, tokens: 30_780, bytes: 357 * mb)]
    }

    func testNothingFreedAtTheDesignPoint() {
        // the plan 1438.3 MB, checkpoints 413 MB held, the app measured 200 MB beyond them: planned available = 4096 - (1438.3 + 413 + 200)
        let plannedFootprint = UInt64(1438.3 * 1_048_576.0)
        let pa = WarningShedding.plannedAvailable(limitBytes: 4096 * mb, plannedFootprintBytes: plannedFootprint, checkpointBytes: 413 * mb, extraBytes: Int64(200 * mb))
        XCTAssertEqual(Double(pa) / 1_048_576, 4096 - 1438.3 - 413 - 200, accuracy: 0.01)
        XCTAssertEqual(WarningShedding.excess(availableBytes: pa, plannedAvailableBytes: pa), 0)
        XCTAssertEqual(WarningShedding.excess(availableBytes: pa - 100 * mb, plannedAvailableBytes: pa), 100 * mb)
        XCTAssertEqual(WarningShedding.excess(availableBytes: pa - 400_000, plannedAvailableBytes: pa), 0, "under the measurement band it is noise")
        XCTAssertEqual(WarningShedding.excess(availableBytes: pa - 600_000, plannedAvailableBytes: pa), 600_000)
        // nothing measured yet: extra 0, the plan is stricter by exactly that much
        let none = WarningShedding.plannedAvailable(limitBytes: 4096 * mb, plannedFootprintBytes: plannedFootprint, checkpointBytes: 413 * mb, extraBytes: 0)
        XCTAssertEqual(none - pa, 200 * mb)
        // a negative extra (the projector the plan counts is not loaded) raises the planned available memory
        let neg = WarningShedding.plannedAvailable(limitBytes: 4096 * mb, plannedFootprintBytes: plannedFootprint, checkpointBytes: 0, extraBytes: -Int64(700 * mb))
        XCTAssertEqual(Double(neg) / 1_048_576, 4096 - 1438.3 + 700, accuracy: 0.01)
        XCTAssertEqual(WarningShedding.plan(excess: 0, checkpoints: cks(), projectorBytes: 684 * mb, projectorRebuildSeconds: 2, readTokensPerSecond: 100), WarningShedding.Plan())
    }

    func testSettledExtraIsKeptPerModelSizeAndProjectorState() {
        let d = UserDefaults(suiteName: "ckpt.test.\(UUID().uuidString)")!
        let k1 = SettledExtra.key(model: "m.gguf", nCtx: 36864, projectorLoaded: true)
        let k2 = SettledExtra.key(model: "m.gguf", nCtx: 36864, projectorLoaded: false)
        let k3 = SettledExtra.key(model: "m.gguf", nCtx: 4096, projectorLoaded: true)
        XCTAssertNil(SettledExtra.read(key: k1, defaults: d))
        SettledExtra.record(Int64(200 * mb), key: k1, defaults: d)
        SettledExtra.record(-Int64(500 * mb), key: k2, defaults: d)
        SettledExtra.record(Int64(150 * mb), key: k1, defaults: d)   // the value the load kept
        XCTAssertEqual(SettledExtra.read(key: k1, defaults: d), Int64(150 * mb))
        XCTAssertEqual(SettledExtra.read(key: k2, defaults: d), -Int64(500 * mb))
        XCTAssertNil(SettledExtra.read(key: k3, defaults: d))
        XCTAssertEqual(SettledExtra.observed(footprint: 2000 * mb, plannedFootprint: 1400 * mb, checkpoints: 400 * mb), Int64(200 * mb))
    }

    func testEqualCostFreesFewerBytes() {
        // two sets with the same rebuild cost (1 s each: one checkpoint of 100 tokens at 100/s, no projector): the one that frees fewer bytes wins
        let c = [WarningShedding.Checkpoint(kind: .turn, tokens: 100, bytes: 50 * mb), WarningShedding.Checkpoint(kind: .beforeLastFrame, tokens: 100, bytes: 80 * mb)]
        let p = WarningShedding.plan(excess: 40 * mb, checkpoints: c, projectorBytes: 0, projectorRebuildSeconds: 0, readTokensPerSecond: 100)
        XCTAssertEqual(p.dropCheckpoints, [.turn])
    }

    func testTheHandlerSheddsNothingInsideTheDesignPoint() async {
        // wired through the provider: with no model loaded there is nothing to shed, the warning is counted and the detail stays empty
        let llm = await MainActor.run { LocalLlamaProvider() }
        await MainActor.run { llm.handleMemoryWarning() }
        let (n, shed) = await MainActor.run { (llm.memoryWarnings, llm.lastWarningShed) }
        XCTAssertEqual(n, 1)
        XCTAssertTrue(shed.isEmpty)
    }

    func testProjectorGoesBeforeAnyCheckpointWhenItCoversTheExcess() {
        let p = WarningShedding.plan(excess: 632 * mb, checkpoints: cks(), projectorBytes: 684 * mb, projectorRebuildSeconds: 2, readTokensPerSecond: 100)
        XCTAssertTrue(p.dropProjector)
        XCTAssertTrue(p.dropCheckpoints.isEmpty)
    }

    func testCheapCheckpointBeforeTheRollingOneWhenNoProjector() {
        let p = WarningShedding.plan(excess: 40 * mb, checkpoints: cks(), projectorBytes: 0, projectorRebuildSeconds: 0, readTokensPerSecond: 100)
        XCTAssertEqual(p.dropCheckpoints, [.system])
        XCTAssertEqual(p.rebuildSeconds, 253 / 100, accuracy: 0.01)   // the rolling one stays: the next turn restores it; the system one's tokens are its fallback cost
    }

    func testProjectorBeforeTheSystemCheckpointWhenTheProjectorIsCheaper() {
        // 22 MB over: the system checkpoint (875 tokens at 108/s = 8 s of fallback read) covers it, the projector (0.8 s to reload) is cheaper
        let c = [WarningShedding.Checkpoint(kind: .system, tokens: 875, bytes: 29 * mb), .init(kind: .rolling, tokens: 32_785, bytes: 404 * mb)]
        let p = WarningShedding.plan(excess: 22 * mb, checkpoints: c, projectorBytes: 707 * mb, projectorRebuildSeconds: 0.8, readTokensPerSecond: 108)
        XCTAssertTrue(p.dropProjector)
        XCTAssertTrue(p.dropCheckpoints.isEmpty)
    }

    func testRollingGoesOnlyWhenNothingCheaperCovers() {
        let p = WarningShedding.plan(excess: 300 * mb, checkpoints: cks(), projectorBytes: 0, projectorRebuildSeconds: 0, readTokensPerSecond: 100)
        XCTAssertEqual(p.dropCheckpoints, [.rolling])
        XCTAssertEqual(p.rebuildSeconds, (30_780 - 253) / 100, accuracy: 0.01)
    }

    func testEverythingWhenNothingCoversTheExcess() {
        let p = WarningShedding.plan(excess: 5000 * mb, checkpoints: cks(), projectorBytes: 684 * mb, projectorRebuildSeconds: 2, readTokensPerSecond: 100)
        XCTAssertTrue(p.dropProjector)
        XCTAssertEqual(p.dropCheckpoints, [.system, .rolling])
    }
}


// target: sim
@MainActor
final class WarningAccountingTests: XCTestCase {
    private let mb: UInt64 = 1_048_576

    func testPendingReturnShrinksAsTheFootprintFallsAndClearsAboveTheShed() {
        let p = PendingReturn(footprintAtShed: 2000 * mb, bytes: 700 * mb)
        XCTAssertEqual(p.pending(footprintNow: 2000 * mb - 200 * mb), 500 * mb)
        XCTAssertEqual(p.pending(footprintNow: 1300 * mb), 0)
        XCTAssertEqual(p.pending(footprintNow: 2000 * mb), 700 * mb)   // at its value at the shed: nothing has come back yet, all of it is pending
        XCTAssertEqual(p.pending(footprintNow: 2000 * mb + 1), 0)       // above it: the memory was used again
        XCTAssertEqual(p.pending(footprintNow: 2300 * mb), 0)       // above it: used again
    }

    func testAShedAwaitingReturnIsClearedWhenATurnStartsAndWhenTheProjectorIsLoaded() async {
        let llm = LocalLlamaProvider()
        llm.debugSetShedAwaitingReturn(PendingReturn(footprintAtShed: 2000 * mb, bytes: 700 * mb))
        llm.turnStarting()
        XCTAssertNil(llm.shedAwaitingReturn)
        llm.debugSetShedAwaitingReturn(PendingReturn(footprintAtShed: 2000 * mb, bytes: 700 * mb))
        _ = await llm.ensureVision()
        XCTAssertNil(llm.shedAwaitingReturn)
        llm.debugSetShedAwaitingReturn(PendingReturn(footprintAtShed: 2000 * mb, bytes: 700 * mb))
        try? await llm.loadVision(mmprojPath: "/nonexistent")
        XCTAssertNil(llm.shedAwaitingReturn)
    }

    func testTheSettledExtraOfALoadOnlyLowersAndANewLoadStartsOver() {
        let llm = LocalLlamaProvider()
        llm.settledDefaults = UserDefaults(suiteName: "ckpt.settle.\(UUID().uuidString)")!
        let key = SettledExtra.key(model: "m.gguf#1", nCtx: 4096, projectorLoaded: true)
        llm.settle(Int64(200 * mb), key: key)
        llm.settle(Int64(260 * mb), key: key)      // a settled state this load has shown is within its design point
        XCTAssertEqual(llm.debugSettledExtra(key: key), Int64(260 * mb))
        llm.settle(Int64(150 * mb), key: key)      // a lower one does not lower it
        XCTAssertEqual(llm.debugSettledExtra(key: key), Int64(260 * mb))
        llm.debugStartLoad()                        // a reload
        llm.settle(Int64(230 * mb), key: key)
        XCTAssertEqual(llm.debugSettledExtra(key: key), Int64(230 * mb))
        let other = SettledExtra.key(model: "m.gguf#2", nCtx: 4096, projectorLoaded: true)   // another file under the same name
        XCTAssertNil(llm.debugSettledExtra(key: other))
        // the turn's peak (30 MB above where the footprint settles) would be recorded as a 30 MB larger extra; the settled reading is what is recorded
        let peak = SettledExtra.observed(footprint: 1730 * mb, plannedFootprint: 1000 * mb, checkpoints: 50 * mb)
        let settled = SettledExtra.observed(footprint: 1700 * mb, plannedFootprint: 1000 * mb, checkpoints: 50 * mb)
        XCTAssertEqual(peak - settled, Int64(30 * mb))
        XCTAssertEqual(SettledExtra.merged(previous: settled, observed: settled), settled)
        XCTAssertEqual(SettledExtra.merged(previous: 3, observed: 5), 5)
        XCTAssertEqual(SettledExtra.merged(previous: nil, observed: 5), 5)
        XCTAssertEqual(SettledExtra.merged(previous: 5, observed: 3), 5)
    }

    func testAnUnsettledReadingIsNotRecordedAndASettledLargerOneReplacesASmallerOne() async {
        let llm = LocalLlamaProvider()
        llm.settledDefaults = UserDefaults(suiteName: "ckpt.settled.\(UUID().uuidString)")!
        let key = SettledExtra.key(model: "m.gguf#1", nCtx: 4096, projectorLoaded: true)
        llm.applySettledReading(1200 * mb, checkpoints: 0, key: key)
        let small = llm.debugSettledExtra(key: key)
        XCTAssertNotNil(small)
        llm.applySettledReading(nil, checkpoints: 0, key: key)          // never settled: nothing recorded
        XCTAssertEqual(llm.debugSettledExtra(key: key), small)
        llm.applySettledReading(1300 * mb, checkpoints: 0, key: key)    // settled and larger: replaces
        XCTAssertEqual(llm.debugSettledExtra(key: key)!, small! + Int64(100 * mb))
        // the reading itself: a footprint that keeps moving is not stable, one that holds is
        let saved = MemoryBudget.footprintProvider
        defer { MemoryBudget.footprintProvider = saved }
        var n: UInt64 = 0
        MemoryBudget.footprintProvider = { n += 10 * 1_048_576; return n }
        let moving = await MemoryBudget.settledFootprintIfStable(intervalMs: 1, maxMs: 20)
        XCTAssertNil(moving)
        MemoryBudget.footprintProvider = { 1000 * 1_048_576 }
        let held = await MemoryBudget.settledFootprintIfStable(intervalMs: 1, maxMs: 20)
        XCTAssertEqual(held, 1000 * 1_048_576)
    }
}

// target: sim
@MainActor
final class PromptToolsSourceTests: XCTestCase {
    func testBetweenTurnsThePromptToolsAreTheOnesOnOfferNow() {
        let llm = LocalLlamaProvider()
        let memory = ToolSpec(name: "search_memory", description: "", schema: .none)
        let look = ToolSpec(name: "look", description: "", schema: .none)
        XCTAssertEqual(llm.promptTools, [])                        // no source: what a turn set (nothing yet)
        var offered = [memory]
        llm.toolSource = { offered }
        XCTAssertEqual(llm.promptTools.map(\.name), ["search_memory"])   // before the first turn the budget already counts the memory tool
        offered = [look, memory]                                   // the camera was switched on
        XCTAssertEqual(llm.promptTools.map(\.name), ["look", "search_memory"])
        llm.promptTools = [memory]                                 // a turn's own setting is kept as the fallback
        llm.toolSource = nil
        XCTAssertEqual(llm.promptTools.map(\.name), ["search_memory"])
    }
}
