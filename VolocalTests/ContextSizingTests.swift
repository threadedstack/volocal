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

    func testFewAttentionLayersMakeALongContextCheap() {
        let q = ContextSizing.automatic(geometry: qwen, trained: 262_144, weightsBytes: 1_300 * mb, params: ContextInitParams(), anchorMB: 97,
                                        ceilingBytes: 4_000 * mb, othersBytes: 1_000 * mb)
        let l = ContextSizing.automatic(geometry: llama, trained: 131_072, weightsBytes: 1_300 * mb, params: ContextInitParams(), anchorMB: nil,
                                        ceilingBytes: 4_000 * mb, othersBytes: 1_000 * mb)
        XCTAssertGreaterThan(q, 2 * l, "the same room holds far more tokens of the hybrid model")
        XCTAssertEqual(q % 256, 0)
    }

    func testNeverAboveTheTrainedLengthNorBelowTheMinimum() {
        XCTAssertEqual(ContextSizing.automatic(geometry: qwen, trained: 8192, weightsBytes: 1_300 * mb, params: ContextInitParams(), anchorMB: nil,
                                               ceilingBytes: 4_000 * mb, othersBytes: 500 * mb), 8192)
        XCTAssertEqual(ContextSizing.automatic(geometry: llama, trained: 131_072, weightsBytes: 3_000 * mb, params: ContextInitParams(), anchorMB: nil,
                                               ceilingBytes: 4_000 * mb, othersBytes: 2_000 * mb), ContextSizing.minimum, "no room: the minimum")
        XCTAssertEqual(ContextSizing.automatic(geometry: llama, trained: 1024, weightsBytes: 3_000 * mb, params: ContextInitParams(), anchorMB: nil,
                                               ceilingBytes: 4_000 * mb, othersBytes: 2_000 * mb), 1024, "a model trained for less")
    }

    func testReservedBytesShrinkTheContext() {
        func size(_ reserve: UInt64) -> Int {
            ContextSizing.automatic(geometry: llama, trained: 131_072, weightsBytes: 800 * mb, params: ContextInitParams(), anchorMB: nil,
                                    ceilingBytes: 4_000 * mb, othersBytes: 500 * mb, reserveBytes: reserve)
        }
        XCTAssertGreaterThan(size(0), size(700 * mb))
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
