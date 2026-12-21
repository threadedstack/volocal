import XCTest
@testable import Volocal

// target: sim (pure arithmetic, UserDefaults and the bundled catalog; no model or device memory)
/// D05: estimator golden values, the fit classes and the n_ctx step-down after a memory warning.
final class MemoryEstimatorTests: XCTestCase {
    private let mb: UInt64 = 1_048_576

    private func qwen35() throws -> CatalogEntry {
        try XCTUnwrap(ModelCatalog.bundled.entries.first { $0.hfFilename == "Qwen_Qwen3.5-2B-Q4_K_S.gguf" })
    }

    func testQwen35EstimateIsDominatedByTheLogitReserveNotKV() throws {
        let e = try qwen35()
        var p = ContextInitParams(); p.nCtx = 2048
        let est = MemoryEstimator.estimate(geometry: e.geometry, weightsBytes: UInt64(e.sizeBytes), params: p)   // raw formula
        // n_ubatch 128 x 248320 vocab x 4 B
        XCTAssertEqual(est.computeBytes, 128 * 248_320 * 4)
        // only 6 of 24 layers hold KV: 6 layers x 2 heads x (256+256) x 2 B x 2048 tokens
        XCTAssertEqual(est.kvBytes, 6 * 2 * 512 * 2 * 2048)
        XCTAssertGreaterThan(est.computeBytes, est.kvBytes * 4)
        XCTAssertGreaterThan(est.recurrentBytes, 0)
        XCTAssertEqual(est.source, "formula")
        XCTAssertEqual(ModelCatalog.estimate(e, params: p).source, "anchored")
        XCTAssertEqual(est.totalBytes, est.weightsBytes + est.footprintBytes)
    }

    func testAnchorPinsTheDefaultConfigAndFormulaMovesOthers() throws {
        let e = try qwen35()
        let g = try XCTUnwrap(e.geometry)
        let anchor = try XCTUnwrap(e.measuredLoadMB)
        let at = MemoryEstimator.estimate(geometry: g, weightsBytes: UInt64(e.sizeBytes), params: ContextInitParams(), anchorMB: anchor)
        XCTAssertEqual(MemoryBudget.mb(at.footprintBytes), anchor, accuracy: 0.2)
        var big = ContextInitParams(); big.nCtx = 4096
        let b = MemoryEstimator.estimate(geometry: g, weightsBytes: UInt64(e.sizeBytes), params: big, anchorMB: anchor)
        XCTAssertEqual(b.footprintBytes - at.footprintBytes, UInt64(6 * 2 * 512 * 2 * 2048))   // + the KV of 2048 more tokens
        XCTAssertEqual(MemoryEstimator.estimate(geometry: g, weightsBytes: 1, params: ContextInitParams()).source, "formula")
    }

    func testFirstMetalUserPaysTheRuntimeInit() throws {
        let e = try qwen35()
        let g = try XCTUnwrap(e.geometry)
        let anchor = try XCTUnwrap(e.measuredLoadMB)
        let p = ContextInitParams()
        let warm = MemoryEstimator.estimate(geometry: g, weightsBytes: UInt64(e.sizeBytes), params: p, anchorMB: anchor)
        let cold = MemoryEstimator.estimate(geometry: g, weightsBytes: UInt64(e.sizeBytes), params: p, anchorMB: anchor, metalCold: true)
        XCTAssertEqual(cold.footprintBytes - warm.footprintBytes, MemoryEstimator.metalInitBytes)
        XCTAssertEqual(cold.source, "anchored")
        // Settled growth of six iPhone cold-Metal loads of this model (MB): the estimate sits on their median and
        // within 15% of the runs around it (the +-20 MB run-to-run spread is not the estimator's error).
        let runs: [Double] = [102.8, 109, 113.5, 118, 130.2, 144.7]
        let errs = runs.map { abs(MemoryEstimator.errorPercent(estimateBytes: cold.footprintBytes, actualBytes: UInt64($0 * 1_048_576)) ?? 100) }
        XCTAssertLessThanOrEqual(abs(MemoryEstimator.errorPercent(estimateBytes: cold.footprintBytes, actualBytes: UInt64(115.75 * 1_048_576)) ?? 100), 3)
        XCTAssertGreaterThanOrEqual(errs.filter { $0 <= 15 }.count, 4)
        var cpu = p; cpu.nGpuLayers = 0
        let none = MemoryEstimator.estimate(geometry: g, weightsBytes: UInt64(e.sizeBytes), params: cpu, anchorMB: anchor, metalCold: true)
        XCTAssertEqual(none.footprintBytes, MemoryEstimator.estimate(geometry: g, weightsBytes: UInt64(e.sizeBytes), params: cpu, anchorMB: anchor).footprintBytes)
    }

    func testMeasuredResidentOnlyRaisesTheEstimate() throws {
        let g = try XCTUnwrap(qwen35().geometry)
        let p = ContextInitParams()
        let base = MemoryEstimator.estimate(geometry: g, weightsBytes: 1_000_000_000, params: p)
        let low = MemoryEstimator.estimate(geometry: g, weightsBytes: 1_000_000_000, params: p, measuredMB: 10)
        XCTAssertEqual(low.footprintBytes, base.footprintBytes)
        let high = MemoryEstimator.estimate(geometry: g, weightsBytes: 1_000_000_000, params: p, measuredMB: 500)
        XCTAssertEqual(high.footprintBytes, 500 * mb)
        XCTAssertEqual(high.source, "measured")
    }

    func testEstimateGrowsWithContextAndUBatch() throws {
        let g = try XCTUnwrap(ModelCatalog.bundled.entries.first { $0.model == "llama-3.2-1b" }?.geometry)
        var small = ContextInitParams(); small.nCtx = 1024; small.nUBatch = 64
        var big = ContextInitParams(); big.nCtx = 4096; big.nUBatch = 256
        let a = MemoryEstimator.estimate(geometry: g, weightsBytes: 0, params: small)
        let b = MemoryEstimator.estimate(geometry: g, weightsBytes: 0, params: big)
        XCTAssertGreaterThan(b.kvBytes, a.kvBytes * 3)
        XCTAssertEqual(b.computeBytes, 4 * a.computeBytes)
    }

    func testNoGeometryFallsBackToCoarseAllowance() {
        let est = MemoryEstimator.estimate(geometry: nil, weightsBytes: 700_000_000, params: ContextInitParams())
        XCTAssertEqual(est.source, "coarse")
        XCTAssertEqual(est.totalBytes, 700_000_000 + MemoryEstimator.coarseOverheadBytes)
    }

    func testErrorPercent() {
        XCTAssertEqual(MemoryEstimator.errorPercent(estimateBytes: 110, actualBytes: 100), 10)
        XCTAssertNil(MemoryEstimator.errorPercent(estimateBytes: 110, actualBytes: 0))
    }

    func testClassifyBoundaries() {
        let c: UInt64 = 1000
        XCTAssertEqual(ModelFit.classify(projectedBytes: 700, ceilingBytes: c), .fits)
        XCTAssertEqual(ModelFit.classify(projectedBytes: 701, ceilingBytes: c), .tight)
        XCTAssertEqual(ModelFit.classify(projectedBytes: 850, ceilingBytes: c), .tight)
        XCTAssertEqual(ModelFit.classify(projectedBytes: 851, ceilingBytes: c), .wontFit)
        XCTAssertEqual(ModelFit.classify(projectedBytes: 1, ceilingBytes: 0), .wontFit)
    }

    func testBigModelsDoNotFitTheColdCeilingWithOthersResident() throws {
        let ceiling = MemoryBudget.coldFallbackCeilingBytes
        let others: UInt64 = 800 * mb
        let e3b = try XCTUnwrap(ModelCatalog.bundled.entries.first { $0.model == "llama-3.2-3b" })
        XCTAssertEqual(ModelCatalog.fit(e3b, ceilingBytes: ceiling, othersBytes: others).verdict, .over)
        let g = try XCTUnwrap(ModelCatalog.bundled.entries.first { $0.model == "gemma-3-1b" })
        XCTAssertNotEqual(ModelCatalog.fit(g, ceilingBytes: ceiling, othersBytes: others).verdict, .over)
    }

    func testNCtxStepsDownOnWarningAndPersists() throws {
        let suite = UserDefaults(suiteName: "d05-test-\(UUID().uuidString)")!
        let saved = MemoryPressure.defaults
        MemoryPressure.defaults = suite
        defer { MemoryPressure.defaults = saved }
        XCTAssertNil(MemoryPressure.nCtxCap)
        XCTAssertEqual(MemoryPressure.effectiveNCtx(requested: 2048), 2048)
        XCTAssertEqual(MemoryPressure.recordWarning(currentNCtx: 2048), 1024)
        XCTAssertEqual(MemoryPressure.effectiveNCtx(requested: 2048), 1024)
        XCTAssertEqual(MemoryPressure.effectiveNCtx(requested: 4096), 1024)
        XCTAssertEqual(MemoryPressure.recordWarning(currentNCtx: 1024), 1024)   // never below the smallest step
        MemoryPressure.clear()
        XCTAssertEqual(MemoryPressure.effectiveNCtx(requested: 2048), 2048)
    }

    func testReloadAfterClearedCapRestoresTheRequestedNCtx() throws {
        let suite = UserDefaults(suiteName: "d05-test-\(UUID().uuidString)")!
        let saved = MemoryPressure.defaults
        MemoryPressure.defaults = suite
        defer { MemoryPressure.defaults = saved }
        var requested = LlamaLoadOptions(); requested.params.nCtx = 2048
        _ = MemoryPressure.recordWarning(currentNCtx: 2048)
        var loaded = requested; loaded.params.nCtx = MemoryPressure.effectiveNCtx(requested: requested.params.nCtx)
        XCTAssertEqual(loaded.params.nCtx, 1024)
        let reload = try XCTUnwrap(LocalLlamaProvider.optionsForReload(requested: requested, loaded: loaded))
        XCTAssertEqual(MemoryPressure.effectiveNCtx(requested: reload.params.nCtx), 1024)   // cap still on
        MemoryPressure.clear()
        XCTAssertEqual(MemoryPressure.effectiveNCtx(requested: reload.params.nCtx), 2048)   // cap gone
    }

    func testGeometryOfAHeaderIsReadFromGGUF() throws {
        let g = ModelGeometry.build(arch: "qwen35", values: [
            "qwen35.block_count": [24], "qwen35.embedding_length": [2048], "qwen35.attention.head_count": [16],
            "qwen35.attention.head_count_kv": [2], "qwen35.attention.key_length": [256], "qwen35.full_attention_interval": [4],
            "qwen35.ssm.state_size": [128], "qwen35.ssm.inner_size": [2048], "qwen35.ssm.conv_kernel": [4], "qwen35.ssm.group_count": [16],
        ], nVocab: 248_320)
        XCTAssertEqual(g?.attnLayers, 6)
        XCTAssertEqual(g?.kvHeads, 2)
        XCTAssertGreaterThan(g?.recurrentBytes ?? 0, 0)
        XCTAssertNil(ModelGeometry.build(arch: "x", values: [:], nVocab: 10))
    }
}
