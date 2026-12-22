// target: sim
import XCTest
import FluidAudio
@testable import Volocal

/// The stateful FlowLM's logic that needs no model: prefill chunking, padding and position arithmetic, the
/// release-asset file mapping, and the atomic install.
final class StatefulTTSTests: XCTestCase {
    typealias Prefill = PocketTtsStatefulPrefill

    func testPlanAdvancesByRealCountOnly() {
        // 20 tokens from slot 125: a full chunk then 4 real tokens, the second written right after the first.
        XCTAssertEqual(Prefill.plan(tokenCount: 20, startPosition: 125), [
            .init(start: 0, count: 16, position: 125), .init(start: 16, count: 4, position: 141),
        ])
        XCTAssertEqual(Prefill.plan(tokenCount: 16, startPosition: 0).count, 1)
        XCTAssertEqual(Prefill.plan(tokenCount: 17, startPosition: 0).map(\.count), [16, 1])
        XCTAssertTrue(Prefill.plan(tokenCount: 0, startPosition: 7).isEmpty)
    }

    func testFillPadsLastChunkWithZeros() {
        let dim = 4
        var buffer = [Float](repeating: 9, count: Prefill.chunkTokens * dim)   // stale data from the previous call
        let chunk = Prefill.Chunk(start: 16, count: 2, position: 100)
        buffer.withUnsafeMutableBufferPointer { b in
            Prefill.fill(b.baseAddress!, dim: dim, chunk: chunk) { token, dst in
                for i in 0..<dim { dst[i] = Float(token * 10 + i) }
            }
        }
        XCTAssertEqual(Array(buffer[0..<4]), [160, 161, 162, 163])
        XCTAssertEqual(Array(buffer[4..<8]), [170, 171, 172, 173])
        XCTAssertTrue(buffer[8...].allSatisfy { $0 == 0 })
    }

    func testChunkMustFitTheCache() {
        XCTAssertTrue(Prefill.fits(.init(start: 0, count: 16, position: 496), capacity: 512))
        XCTAssertFalse(Prefill.fits(.init(start: 0, count: 4, position: 497), capacity: 512))   // pads to 16 slots
    }

    func testAssetNamesAreFlattened() {
        XCTAssertEqual(PocketTtsStatefulModel.files.map(\.asset), [
            "flowlm_stateful__coremldata.bin", "flowlm_stateful__metadata.json", "flowlm_stateful__model.mil",
            "flowlm_stateful__weights__weight.bin", "flowlm_stateful__analytics__coremldata.bin",
        ])
        XCTAssertEqual(PocketTtsStatefulModel.baseURL.absoluteString,
                       "https://github.com/threadedstack/volocal/releases/download/tts-stateful-v1/")
    }

    // MARK: install

    private func tempDir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("stateful-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    private func makeAssets(in dir: URL, skipping: String? = nil) throws {
        for (asset, _) in PocketTtsStatefulModel.files where asset != skipping {
            try Data(asset.utf8).write(to: dir.appendingPathComponent(asset))
        }
    }

    func testEnsureInstallsCompleteModelAtomically() async throws {
        let assets = try tempDir(), repo = try tempDir()
        try makeAssets(in: assets)
        XCTAssertFalse(PocketTtsStatefulModel.isInstalled(in: repo))
        let url = try await PocketTtsStatefulDownloader.ensure(repoDirectory: repo, baseURL: assets)
        XCTAssertEqual(url.lastPathComponent, "flowlm_stateful.mlmodelc")
        XCTAssertTrue(PocketTtsStatefulModel.isInstalled(in: repo))
        let weights = try String(contentsOf: url.appendingPathComponent("weights/weight.bin"), encoding: .utf8)
        XCTAssertEqual(weights, "flowlm_stateful__weights__weight.bin")
        // No temp directory is left beside the model.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: repo.path), ["flowlm_stateful.mlmodelc"])
    }

    func testFailedDownloadLeavesNoPartialModel() async throws {
        let assets = try tempDir(), repo = try tempDir()
        try makeAssets(in: assets, skipping: "flowlm_stateful__model.mil")
        do {
            _ = try await PocketTtsStatefulDownloader.ensure(repoDirectory: repo, baseURL: assets)
            XCTFail("a missing file must fail the download")
        } catch {}
        XCTAssertFalse(PocketTtsStatefulModel.isInstalled(in: repo))
        XCTAssertFalse(FileManager.default.fileExists(atPath: PocketTtsStatefulModel.modelURL(in: repo).path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: repo.path), [])
    }

    func testWantedOnlyWhenSupportedAndMissing() async throws {
        let assets = try tempDir(), repo = try tempDir()
        XCTAssertTrue(ModelRegistry.statefulTTSWanted(repo: repo, supported: true))
        XCTAssertFalse(ModelRegistry.statefulTTSWanted(repo: repo, supported: false))   // iOS 17: never fetched
        try makeAssets(in: assets)
        _ = try await PocketTtsStatefulDownloader.ensure(repoDirectory: repo, baseURL: assets)
        XCTAssertFalse(ModelRegistry.statefulTTSWanted(repo: repo, supported: true))
    }
}
