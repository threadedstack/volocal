import XCTest
@testable import Volocal

// target: sim (pure logic, no model or device memory dependency)
/// P01: catalog resolution of persona default models, the memory-fit gate and the load-state labels.
@MainActor
final class ModelResolverTests: XCTestCase {
    func testResolvesCatalogIDAndFileNameToTheSameEntry() {
        let a = ModelResolver.resolve("gemma-3-1b")
        let b = ModelResolver.resolve("gemma-3-1b-it-Q4_K_M.gguf")
        XCTAssertEqual(a.id, "gemma-3-1b-it-Q4_K_M.gguf")
        XCTAssertEqual(a.entry, b.entry)
        XCTAssertNotNil(a.entry)
    }

    func testUnknownNameStillResolvesByFileName() {
        let r = ModelResolver.resolve("my-import.gguf")
        XCTAssertNil(r.entry)
        XCTAssertEqual(r.id, "my-import.gguf")
    }

    func testLoadStateLabels() {
        XCTAssertEqual(ModelLoadState.idle.label, "idle")
        XCTAssertEqual(ModelLoadState.loading("a").label, "loading:a")
        XCTAssertEqual(ModelLoadState.ready("a").label, "ready:a")
        XCTAssertEqual(ModelLoadState.failed("x").label, "failed:x")
    }

    func testFitUsesTheModelsSavedBatchConfigNotJustNCtx() {
        let r = ModelResolver.resolve("gemma-3-1b")
        let store = SettingsStore.shared
        let before = store.contextParams(forModelID: r.id)
        defer { store.setContextParams(before, forModelID: r.id) }
        var q = ContextInitParams(); q.nCtx = 32768
        store.setContextParams(q, forModelID: r.id)
        let small = ModelFit.classify(r, residentLLMBytes: 0).needMB
        var p = q; p.nBatch = 4096; p.nUBatch = 4096
        store.setContextParams(p, forModelID: r.id)
        let big = ModelFit.classify(r, residentLLMBytes: 0)
        XCTAssertGreaterThan(big.needMB, 4096, "n_ubatch 4096 x 262144 vocab x 4 B of logits (4 GB) is counted")
        _ = small
        XCTAssertEqual(big.fit, .wontFit)
    }
}
