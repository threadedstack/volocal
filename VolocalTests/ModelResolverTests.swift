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

    func testFitBoundaries() {
        XCTAssertEqual(ModelFit.classify(needBytes: 1_000, headroomBytes: 2_000), .fits)
        XCTAssertEqual(ModelFit.classify(needBytes: 1_800, headroomBytes: 2_000), .tight)
        XCTAssertEqual(ModelFit.classify(needBytes: 2_001, headroomBytes: 2_000), .wontFit)
        XCTAssertEqual(ModelFit.classify(needBytes: 0, headroomBytes: 0), .fits)
    }

    func testNeedGrowsWithContext() {
        let small = ModelFit.needBytes(fileBytes: 1_000_000_000, nCtx: 1024)
        let big = ModelFit.needBytes(fileBytes: 1_000_000_000, nCtx: 4096)
        XCTAssertGreaterThan(big, small)
        XCTAssertGreaterThan(small, 1_000_000_000)
    }

    func testLoadStateLabels() {
        XCTAssertEqual(ModelLoadState.idle.label, "idle")
        XCTAssertEqual(ModelLoadState.loading("a").label, "loading:a")
        XCTAssertEqual(ModelLoadState.ready("a").label, "ready:a")
        XCTAssertEqual(ModelLoadState.failed("x").label, "failed:x")
    }
}
