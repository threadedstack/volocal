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

    // MARK: the step function's input layer

    func testInputLayerIsLinearWithNaNAsBOS() {
        // 2 outputs, 3 inputs. The NaN element takes the BOS value.
        let layer = PocketTtsStatefulModel.InputLayer(weight: [1, 2, 3, 0.5, 0, -1], bias: [10, 20])
        XCTAssertEqual(layer.inputs, 3)
        XCTAssertEqual(layer.outputs, 2)
        var out = [Float](repeating: 0, count: 2)
        layer.apply(latent: [2, .nan, 4], bos: [7, 8, 9], into: &out)
        XCTAssertEqual(out, [40, 17])   // 10 + 1·2 + 2·8 + 3·4 and 20 + 0.5·2 + 0·8 − 1·4
    }

    /// A model folder with a `prefill` and a `step` function that both declare `linear_0_bias_0` (as the real
    /// model does), each with its own blob in the weight file.
    private func makeModel(stepBiasType: String = "fp32", sentinel: UInt32 = 0xDEAD_BEEF, byteCount: UInt64? = nil) throws -> URL {
        let dir = try tempDir()
        var bin = Data(count: 64)
        func blob(_ values: [Float]) -> Int {
            let offset = bin.count
            var header = Data(count: 64)
            header.withUnsafeMutableBytes {
                $0.storeBytes(of: sentinel, as: UInt32.self)
                $0.storeBytes(of: byteCount ?? UInt64(values.count * 4), toByteOffset: 8, as: UInt64.self)
                $0.storeBytes(of: UInt64(offset + 64), toByteOffset: 16, as: UInt64.self)
            }
            bin.append(header)
            values.withUnsafeBufferPointer { bin.append(Data(buffer: $0)) }
            return offset
        }
        let prefillBias = blob([9, 9, 9]), weight = blob([1, 2, 3, 4, 5, 6]), stepBias = blob([0.5, -0.5])
        func const(_ type: String, _ shape: String, _ name: String, _ offset: Int) -> String {
            "            tensor<\(type), \(shape)> \(name) = const()[name = string(\"\(name)\"), val = tensor<\(type), \(shape)>(BLOBFILE(path = string(\"@model_path/weights/weight.bin\"), offset = uint64(\(offset))))];"
        }
        let mil = [
            "program(1.3)", "{",
            "    func prefill<ios18>(tensor<fp32, [1, 16, 1024]> cond) {",
            const("fp32", "[3]", "linear_0_bias_0", prefillBias),
            "    }",
            "    func step<ios18>(tensor<fp32, [32]> bos_emb) {",
            const("fp32", "[2, 3]", "input_linear_weight", weight),
            const(stepBiasType, "[2]", "linear_0_bias_0", stepBias),
            "            tensor<fp32, [1, 1, 2]> x_1 = linear(bias = linear_0_bias_0, weight = input_linear_weight, x = input_1)[name = string(\"linear_0\")];",
            "    }", "}",
        ].joined(separator: "\n")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("weights"), withIntermediateDirectories: true)
        try Data(mil.utf8).write(to: dir.appendingPathComponent("model.mil"))
        try bin.write(to: dir.appendingPathComponent("weights/weight.bin"))
        return dir
    }

    func testInputLayerIsReadFromTheStepFunction() throws {
        let layer = try PocketTtsStatefulModel.stepInputLayer(modelURL: try makeModel())
        XCTAssertEqual(layer.weight, [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(layer.bias, [0.5, -0.5])   // the step function's constant, not prefill's of the same name
    }

    func testUnreadableInputLayerFailsTheLoad() throws {
        typealias E = PocketTtsStatefulModel.InputLayerError
        XCTAssertThrowsError(try PocketTtsStatefulModel.stepInputLayer(modelURL: try makeModel(stepBiasType: "fp16"))) {
            XCTAssertEqual($0 as? E, .notFound("linear_0_bias_0"))
        }
        XCTAssertThrowsError(try PocketTtsStatefulModel.stepInputLayer(modelURL: try makeModel(sentinel: 1))) {
            XCTAssertEqual($0 as? E, .badBlob("linear_0_bias_0"))
        }
        // A size field larger than the file fails the load like any other bad blob.
        XCTAssertThrowsError(try PocketTtsStatefulModel.stepInputLayer(modelURL: try makeModel(byteCount: 0xFFFF_FFFF_FFFF_FFF8))) {
            XCTAssertEqual($0 as? E, .badBlob("linear_0_bias_0"))
        }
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
