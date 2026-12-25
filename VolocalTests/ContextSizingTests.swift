import XCTest
@testable import Volocal

// target: sim
final class ContextSizingTests: XCTestCase {
    private let mb: UInt64 = 1_048_576
    /// Qwen3.5 2B: 6 attention layers, 2 KV heads, head 256 (12 KiB of f16 KV per token), trained for 262144.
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
        // Measured on the phone: 36864 tokens with every model and the projector up is the largest size at which it keeps the voice
        // model in memory while speaking with the camera on (47872 pages all the time).
        // The inputs the app passes for the default model: the catalog's file size and projector (plus the encoder buffer), anchor 97 MB.
        let e = try XCTUnwrap(ModelCatalog.bundled.entries.first { $0.hfFilename == "Qwen_Qwen3.5-2B-Q4_K_S.gguf" })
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

    func testNoExcessWhenTheFloorIsKept() {
        // available 2025 MB with the weights 1266 MB: floor 1391 + 1266 = 2657 MB: short by 632 MB
        XCTAssertEqual(WarningShedding.excess(availableBytes: 2025 * mb, weightsBytes: 1266 * mb), 632 * mb)
        XCTAssertEqual(WarningShedding.excess(availableBytes: 2700 * mb, weightsBytes: 1266 * mb), 0)
        XCTAssertEqual(WarningShedding.plan(excess: 0, checkpoints: cks(), projectorBytes: 684 * mb, projectorRebuildSeconds: 2, readTokensPerSecond: 100), WarningShedding.Plan())
    }

    func testProjectorGoesBeforeAnyCheckpointWhenItCoversTheExcess() {
        let p = WarningShedding.plan(excess: 632 * mb, checkpoints: cks(), projectorBytes: 684 * mb, projectorRebuildSeconds: 2, readTokensPerSecond: 100)
        XCTAssertTrue(p.dropProjector)
        XCTAssertTrue(p.dropCheckpoints.isEmpty)
    }

    func testCheapCheckpointBeforeTheRollingOneWhenNoProjector() {
        let p = WarningShedding.plan(excess: 40 * mb, checkpoints: cks(), projectorBytes: 0, projectorRebuildSeconds: 0, readTokensPerSecond: 100)
        XCTAssertEqual(p.dropCheckpoints, [.system])
        XCTAssertEqual(p.rebuildSeconds, 0, accuracy: 0.01)   // the rolling one stays: the next turn restores it, nothing is re-read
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
