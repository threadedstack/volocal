import XCTest
@testable import Volocal

// target: sim
final class ModelCatalogTests: XCTestCase {
    func testBundledCatalogDecodesWithUniqueIDsAndPlausibleSizes() throws {
        let c = try ModelCatalog.loadBundled()
        XCTAssertGreaterThanOrEqual(c.entries.count, 7)
        XCTAssertEqual(Set(c.entries.map(\.id)).count, c.entries.count)
        for e in c.entries {
            XCTAssertTrue((300_000_000...3_500_000_000).contains(e.sizeBytes), e.id)
            XCTAssertEqual(e.sha256?.count, 64, e.id)
            XCTAssertEqual(e.downloadURL.absoluteString, "https://huggingface.co/\(e.hfRepo)/resolve/main/\(e.hfFilename)")
        }
        XCTAssertEqual(c.defaultEntry.hfFilename, "Qwen_Qwen3.5-2B-Q4_K_S.gguf")
        XCTAssertTrue(c.defaultEntry.thinking)
    }

    func testDroppedModelsAreNotInCatalog() {
        let names = ModelCatalog.bundled.entries.map { $0.model.lowercased() }
        XCTAssertFalse(names.contains { $0.contains("smollm3") || $0.contains("qwen3-4b") })
    }

    func testClassifyIPhone13ProMaxIsMid() {
        let p = DeviceTierClassifier.classify(identifier: "iPhone14,3", ramBytes: 6_000_000_000)
        XCTAssertEqual(p.chip, "A15"); XCTAssertEqual(p.ramBand, "4-6"); XCTAssertEqual(p.tier, .mid)
    }

    func testClassifyTable() {
        XCTAssertEqual(DeviceTierClassifier.classify(identifier: "iPhone16,1", ramBytes: 8_000_000_000).tier, .high)
        XCTAssertEqual(DeviceTierClassifier.classify(identifier: "iPhone12,1", ramBytes: 4_000_000_000).tier, .low)
        XCTAssertEqual(DeviceTierClassifier.classify(identifier: "iPhone17,1", ramBytes: 8_000_000_000).tier, .high)
        XCTAssertEqual(DeviceTierClassifier.classify(identifier: "iPhone99,1", ramBytes: 12_000_000_000).tier, .flagship)
    }

    func testMidTierRecommendsDefaultFirstAndOffersTightOnlyUnderCeiling() {
        let c = ModelCatalog.bundled
        let recs = c.recommended(tier: .mid, ceilingBytes: 3_000_000_000)
        XCTAssertEqual(recs.first?.entry.id, c.defaultID)
        for r in recs { XCTAssertLessThanOrEqual(Double(r.fit.needBytes), 0.85 * 3_000_000_000, r.entry.id) }
        // A tiny ceiling excludes the 3B / 2.6B models but a big one admits them.
        let small = c.recommended(tier: .mid, ceilingBytes: 2_000_000_000).map(\.entry.model)
        XCTAssertFalse(small.contains("llama-3.2-3b"))
        XCTAssertTrue(c.recommended(tier: .mid, ceilingBytes: 5_000_000_000).map(\.entry.model).contains("llama-3.2-3b"))
    }

    func testRejectsPathEscapingEntries() throws {
        var e = ModelCatalog.bundled.defaultEntry
        e.hfFilename = "../evil.gguf"
        XCTAssertThrowsError(try ModelCatalog.validate(e))
    }

    func testOnlineRefreshFallsBackToBundledOnFailure() async {
        let c = ModelCatalog.bundled
        let out = await c.refreshed(tier: .mid, fetch: { _, _ in throw URLError(.notConnectedToInternet) })
        XCTAssertEqual(out.entries, c.entries)
    }

    func testOnlineRefreshTimesOutAndMergesRules() async {
        let c = ModelCatalog.bundled
        let slow = await c.refreshed(tier: .mid, fetch: { _, _ in try await Task.sleep(for: .seconds(5)); return Data() }, timeout: 0.2)
        XCTAssertEqual(slow.entries, c.entries)
        let rules = #"{"tiers":{"mid":{"candidates":[{"model":"x","hf_repo":"a/b","hf_filename":"x-Q4.gguf","size_bytes":900000000}]}}}"#
        let merged = await c.refreshed(tier: .mid, fetch: { _, _ in Data(rules.utf8) })
        XCTAssertEqual(merged.entries.count, c.entries.count + 1)
        XCTAssertEqual(merged.defaultID, c.defaultID)
        let unsafe = #"{"tiers":{"mid":{"candidates":[{"model":"x","hf_repo":"a/../b","hf_filename":"x.gguf","size_bytes":9}]}}}"#
        XCTAssertTrue(ModelCatalog.entries(fromRules: Data(unsafe.utf8), tier: .mid).isEmpty)
    }

    func testRegistryDefaultComesFromCatalog() {
        XCTAssertEqual(ModelRegistry.llmFilename, ModelCatalog.bundled.defaultEntry.hfFilename)
        XCTAssertEqual(ModelRegistry.llmDownloadURL, ModelCatalog.bundled.defaultEntry.downloadURL.absoluteString)
    }
}
