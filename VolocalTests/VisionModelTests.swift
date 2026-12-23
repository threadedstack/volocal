import XCTest
import CryptoKit
@testable import Volocal

// target: sim
/// V01: vision projectors (mmproj): HF pairing on real repo trees, catalog decode, download chaining, delete cascade, fit.
@MainActor
final class VisionModelTests: XCTestCase {
    private var tmp: URL!
    private var root: URL!

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("v01-\(UUID().uuidString)")
        root = tmp.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: tmp) }

    /// Real `https://huggingface.co/api/models/<repo>/tree/main?recursive=true` responses (VolocalTests/Resources/hf-trees).
    private func tree(_ repo: String) throws -> [HFFile] {
        let name = repo.replacingOccurrences(of: "/", with: "_")
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json"), "fixture \(name).json")
        return try HFParse.tree(Data(contentsOf: url))
    }

    // MARK: Pairing

    func testQwen35TwoBPairsWithTheF16ProjectorForEveryQuant() throws {
        let files = try tree("bartowski/Qwen_Qwen3.5-2B-GGUF")
        XCTAssertTrue(HFParse.isVisionRepo(files))
        XCTAssertEqual(HFParse.projectors(files).map(\.path).sorted(), ["mmproj-Qwen_Qwen3.5-2B-bf16.gguf", "mmproj-Qwen_Qwen3.5-2B-f16.gguf"])
        for model in ["Qwen_Qwen3.5-2B-Q4_K_S.gguf", "Qwen_Qwen3.5-2B-Q4_K_M.gguf", "Qwen_Qwen3.5-2B-Q8_0.gguf", "Qwen_Qwen3.5-2B-IQ3_XS.gguf"] {
            XCTAssertEqual(HFParse.defaultProjector(for: model, in: files)?.path, "mmproj-Qwen_Qwen3.5-2B-f16.gguf", model)
        }
        // f16 beats bf16 unconditionally (A15 Metal has no bf16), even for a bf16 model
        XCTAssertEqual(HFParse.defaultProjector(for: "Qwen_Qwen3.5-2B-bf16.gguf", in: files)?.path, "mmproj-Qwen_Qwen3.5-2B-f16.gguf")
        // ... but a repo whose only projector is bf16 still gets it
        let onlyBF = files.filter { !$0.path.hasSuffix("2B-f16.gguf") }
        XCTAssertEqual(HFParse.defaultProjector(for: "Qwen_Qwen3.5-2B-Q4_K_M.gguf", in: onlyBF)?.path, "mmproj-Qwen_Qwen3.5-2B-bf16.gguf")
        // the tree's size and LFS sha are the catalog's pinned values
        let f16 = try XCTUnwrap(HFParse.defaultProjector(for: "Qwen_Qwen3.5-2B-Q4_K_S.gguf", in: files))
        let m = try XCTUnwrap(ModelCatalog.bundled.defaultEntry.mmproj)
        XCTAssertEqual(f16.size, 668_227_136)
        XCTAssertEqual(f16.sha256, m.sha256)
        XCTAssertEqual(f16.path, m.hfFilename)
    }

    func testSeveralProjectorsPickExactThenClosestHigherThenHighest() throws {
        let files = try tree("unsloth/Qwen3.5-0.8B-GGUF")
        XCTAssertEqual(HFParse.projectors(files).map(\.path).sorted(), ["mmproj-BF16.gguf", "mmproj-F16.gguf", "mmproj-F32.gguf"])
        XCTAssertEqual(HFParse.defaultProjector(for: "Qwen3.5-0.8B-Q4_K_M.gguf", in: files)?.path, "mmproj-F16.gguf", "closest higher quality, never BF16")
        XCTAssertEqual(HFParse.defaultProjector(for: "Qwen3.5-0.8B-BF16.gguf", in: files)?.path, "mmproj-F16.gguf", "bf16 model still gets f16")
        XCTAssertEqual(HFParse.defaultProjector(for: "Qwen3.5-0.8B-F16.gguf", in: files)?.path, "mmproj-F16.gguf", "exact precision")
        XCTAssertEqual(HFParse.defaultProjector(for: "Qwen3.5-0.8B-F32.gguf", in: files)?.path, "mmproj-F32.gguf", "exact precision")
        XCTAssertEqual(HFParse.defaultProjector(for: "weights.gguf", in: files)?.path, "mmproj-F32.gguf", "no precision in the name: highest quality")
        // PocketPal's precision/rank helpers
        XCTAssertEqual(HFParse.precision("Qwen_Qwen3.5-2B-Q4_K_S.gguf"), "q4")
        XCTAssertEqual(HFParse.precision("model-IQ3_XS.gguf"), "q3")
        XCTAssertEqual(HFParse.precision("mmproj-model-f16.gguf"), "f16")
        XCTAssertNil(HFParse.precision("tokenizer.gguf"))
        XCTAssertLessThan(HFParse.quantRank("q8"), HFParse.quantRank("f16"))
    }

    func testRepoWithOneProjectorUsesIt() throws {
        let files = try tree("ggml-org/gemma-3-4b-it-GGUF")
        XCTAssertEqual(HFParse.projectors(files).map(\.path), ["mmproj-model-f16.gguf"])
        XCTAssertEqual(HFParse.defaultProjector(for: "gemma-3-4b-it-Q4_K_M.gguf", in: files)?.path, "mmproj-model-f16.gguf")
        XCTAssertTrue(HFParse.selectableModels(files).allSatisfy { !$0.isMMProj }, "a projector is never a selectable model")
    }

    func testTextOnlyRepoIsNotVision() throws {
        let files = try tree("bartowski/Llama-3.2-1B-Instruct-GGUF")
        XCTAssertFalse(HFParse.isVisionRepo(files))
        XCTAssertNil(HFParse.defaultProjector(for: "Llama-3.2-1B-Instruct-Q4_K_M.gguf", in: files))
        XCTAssertNil(ModelDownloader.projectorSpec(for: "Llama-3.2-1B-Instruct-Q4_K_M.gguf", repo: "bartowski/Llama-3.2-1B-Instruct-GGUF", in: files))
    }

    func testProjectorFilenamePattern() {
        for n in ["mmproj-F16.gguf", "Foo-mmproj-f16.gguf", "mmproj.model.gguf", "MMPROJ_x.GGUF"] { XCTAssertTrue(HFParse.isMMProj(n), n) }
        for n in ["Qwen3-Q4_K_M.gguf", "mmproj.gguf", "mmproj-F16.bin"] { XCTAssertFalse(HFParse.isMMProj(n), n) }
    }

    func testDownloadSpecOfAVisionModelCarriesItsProjector() throws {
        let files = try tree("bartowski/Qwen_Qwen3.5-2B-GGUF")
        let p = try XCTUnwrap(ModelDownloader.projectorSpec(for: "Qwen_Qwen3.5-2B-Q4_K_M.gguf", repo: "bartowski/Qwen_Qwen3.5-2B-GGUF", in: files))
        XCTAssertEqual(p.file, "mmproj-Qwen_Qwen3.5-2B-f16.gguf")
        XCTAssertEqual(p.sha256?.count, 64)
    }

    // MARK: Catalog

    func testBundledCatalogPairsTheDefaultQwenEntriesOnly() throws {
        let c = ModelCatalog.bundled
        let qwen = c.entries.filter { $0.hfRepo == "bartowski/Qwen_Qwen3.5-2B-GGUF" }
        XCTAssertEqual(qwen.count, 2)
        for e in qwen {
            XCTAssertEqual(e.mmproj, ProjectorRef(hfRepo: "bartowski/Qwen_Qwen3.5-2B-GGUF", hfFilename: "mmproj-Qwen_Qwen3.5-2B-f16.gguf",
                                                  sizeBytes: 668_227_136, sha256: "044a0ea136cca70711ae16e23b24d754b44eab6f2462d187aee4d7c7a9503d36"))
        }
        XCTAssertNotNil(c.defaultEntry.mmproj)
        XCTAssertTrue(c.entries.filter { $0.hfRepo != "bartowski/Qwen_Qwen3.5-2B-GGUF" }.allSatisfy { $0.mmproj == nil })
    }

    private func catalogJSON(mmproj: String?) -> Data {
        let m = mmproj.map { ",\"mmproj\":\($0)" } ?? ""
        return Data("""
        {"version":1,"defaultID":"a/b/m.gguf","entries":[{"model":"m","displayName":"M","quant":"Q4_K_M","hfRepo":"a/b","hfFilename":"m.gguf","params":1,
        "sizeBytes":10,"sha256":null,"minRamGB":1,"thinking":false,"chatTemplateHint":"","tags":[]\(m)}]}
        """.utf8)
    }

    func testCatalogDecodesWithAndWithoutMmproj() throws {
        XCTAssertNil(try ModelCatalog.decode(catalogJSON(mmproj: nil)).entries[0].mmproj)
        let ok = #"{"hfRepo":"a/b","hfFilename":"mmproj-F16.gguf","sizeBytes":5,"sha256":"\#(String(repeating: "a", count: 64))"}"#
        XCTAssertEqual(try ModelCatalog.decode(catalogJSON(mmproj: ok)).entries[0].mmproj?.relativePath, "hf/a/b/mmproj-F16.gguf")
        for bad in [#"{"hfRepo":"a/b","hfFilename":"m2.gguf","sizeBytes":5,"sha256":"\#(String(repeating: "a", count: 64))"}"#,   // not an mmproj name
                    #"{"hfRepo":"a/b","hfFilename":"mmproj-F16.gguf","sizeBytes":0,"sha256":"\#(String(repeating: "a", count: 64))"}"#,
                    #"{"hfRepo":"a/b","hfFilename":"mmproj-F16.gguf","sizeBytes":5,"sha256":"zz"}"#,
                    #"{"hfRepo":"../b","hfFilename":"mmproj-F16.gguf","sizeBytes":5,"sha256":"\#(String(repeating: "a", count: 64))"}"#] {
            XCTAssertThrowsError(try ModelCatalog.decode(catalogJSON(mmproj: bad)), bad)
        }
    }

    func testRecordsDecodeWithoutProjectorFields() throws {
        // models.json written before V01 has none of the new keys
        let old = ModelRecord(id: "local/x.gguf", origin: .local, displayName: "x", relativePath: "local/x.gguf", sizeBytes: 1, params: nil,
                              chatTemplateID: nil, ggufMeta: nil, addedAt: Date())
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        for k in ["mmprojRelativePath", "mmprojSizeBytes", "mmprojSHA256"] { obj[k] = nil }
        let back = try JSONDecoder().decode(ModelRecord.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertFalse(back.visionCapable)
        XCTAssertNil(back.mmprojRelativePath)
    }

    // MARK: Store: records, status, delete cascade

    private func put(_ rel: String, bytes: Int = 4096) throws {
        let u = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (Data("GGUF".utf8) + Data(count: bytes)).write(to: u)
    }

    private func makeDownloader() -> ModelDownloader {
        ModelDownloader(store: ModelFileStore(root: root), freeForPreflight: { 10_000_000_000 }, freeRaw: { 10_000_000_000 }, tokenProvider: { nil },
                        setIdleTimerDisabled: { _ in }, persistQueue: false, progressInterval: .milliseconds(50), retryDelay: { _ in .milliseconds(10) })
    }

    private func makeStore(_ d: ModelDownloader? = nil, catalog: ModelCatalog = .bundled, observe: Bool = false) -> LocalModelStore {
        LocalModelStore(files: ModelFileStore(root: root), file: tmp.appendingPathComponent("models.json"), catalog: catalog,
                        readMeta: { _, _ in throw GGUFError.badMagic }, cachedMeta: { _ in nil }, freeSpace: { .max / 2 },
                        defaultModelPath: { nil }, forgetActive: { _ in }, observeDownloads: observe, downloader: d ?? makeDownloader())
    }

    private let qwenDir = "hf/bartowski/Qwen_Qwen3.5-2B-GGUF"

    func testAnMmprojFileIsNeverAModelWhereverItIs() async throws {
        try put("local/mmproj-Foo-F16.gguf")
        try put("local/real-Q4_K_M.gguf")
        let store = makeStore()
        XCTAssertEqual(store.records.map(\.fileName), ["real-Q4_K_M.gguf"])
        let src = tmp.appendingPathComponent("mmproj-Bar-F16.gguf")
        try Data("GGUF".utf8).write(to: src)
        do { _ = try await store.importModel(from: src); XCTFail("an mmproj must not import as a model") }
        catch let e as ModelStoreError { if case .invalid = e {} else { XCTFail("\(e)") } }
    }

    func testProjectorFileIsNeverAModelAndPresetsArePaired() throws {
        try put("\(qwenDir)/Qwen_Qwen3.5-2B-Q4_K_S.gguf")
        try put("\(qwenDir)/mmproj-Qwen_Qwen3.5-2B-f16.gguf")
        let store = makeStore()
        XCTAssertEqual(store.records.map(\.fileName), ["Qwen_Qwen3.5-2B-Q4_K_S.gguf"])
        let r = try XCTUnwrap(store.records.first)
        XCTAssertTrue(r.visionCapable)
        XCTAssertEqual(r.mmprojRelativePath, "\(qwenDir)/mmproj-Qwen_Qwen3.5-2B-f16.gguf")
        XCTAssertEqual(r.mmprojSizeBytes, 668_227_136)
        XCTAssertEqual(store.projectorStatus(for: r), .downloaded)
        XCTAssertEqual(store.projectorURL(for: r)?.lastPathComponent, "mmproj-Qwen_Qwen3.5-2B-f16.gguf")
        let j = try XCTUnwrap((store.json["models"] as? [[String: Any]])?.first)
        XCTAssertEqual(j["visionCapable"] as? Bool, true)
        XCTAssertEqual(j["projectorStatus"] as? String, "downloaded")
    }

    func testStatusNotNeededMissingAndDownloading() async throws {
        try put("local/text-Q4_K_M.gguf")
        try put("\(qwenDir)/Qwen_Qwen3.5-2B-Q4_K_S.gguf")
        let d = makeDownloader()
        let store = makeStore(d)
        let text = try XCTUnwrap(store.record(fileName: "text-Q4_K_M.gguf"))
        let qwen = try XCTUnwrap(store.record(fileName: "Qwen_Qwen3.5-2B-Q4_K_S.gguf"))
        XCTAssertEqual(store.projectorStatus(for: text), .notNeeded)
        XCTAssertNil(store.projectorURL(for: text))
        XCTAssertFalse(text.visionCapable)
        XCTAssertEqual(store.projectorStatus(for: qwen), .missing)
        XCTAssertNil(store.projectorURL(for: qwen))
        // a text-only model has nothing to download
        do { _ = try await store.downloadProjector(for: text); XCTFail("text-only model must not download a projector") }
        catch let e as ModelStoreError { XCTAssertEqual(e, .noProjector(text.id)) }
        // downloadProjector queues the pinned projector through the downloader
        let it = try await store.downloadProjector(for: qwen)
        XCTAssertEqual(it.id, "bartowski/Qwen_Qwen3.5-2B-GGUF/mmproj-Qwen_Qwen3.5-2B-f16.gguf")
        XCTAssertEqual(it.spec.sha256, "044a0ea136cca70711ae16e23b24d754b44eab6f2462d187aee4d7c7a9503d36")
        XCTAssertEqual(store.projectorStatus(for: qwen), .downloading)
        d.cancel(id: it.id)
        _ = await d.wait(id: it.id)
        XCTAssertEqual(store.projectorStatus(for: qwen), .missing)
    }

    func testDeletingAModelDeletesItsProjectorUnlessAnotherModelUsesIt() async throws {
        try put("\(qwenDir)/Qwen_Qwen3.5-2B-Q4_K_S.gguf")
        try put("\(qwenDir)/Qwen_Qwen3.5-2B-Q4_K_M.gguf")
        try put("\(qwenDir)/mmproj-Qwen_Qwen3.5-2B-f16.gguf", bytes: 8192)
        let store = makeStore()
        XCTAssertEqual(store.records.count, 2)
        let proj = root.appendingPathComponent("\(qwenDir)/mmproj-Qwen_Qwen3.5-2B-f16.gguf")

        let first = try await store.delete(id: "bartowski/Qwen_Qwen3.5-2B-GGUF/Qwen_Qwen3.5-2B-Q4_K_S.gguf")
        XCTAssertEqual(first.projectorFreedBytes, 0, "the other quant still uses the projector")
        XCTAssertTrue(FileManager.default.fileExists(atPath: proj.path))

        let second = try await store.delete(id: "bartowski/Qwen_Qwen3.5-2B-GGUF/Qwen_Qwen3.5-2B-Q4_K_M.gguf")
        XCTAssertEqual(second.projectorFreedBytes, 8196)
        XCTAssertGreaterThan(second.freedBytes, second.projectorFreedBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: proj.path))
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(qwenDir).path), "empty repo folder pruned")
    }

    func testDeleteCancelsAnInFlightProjectorDownload() async throws {
        try put("\(qwenDir)/Qwen_Qwen3.5-2B-Q4_K_S.gguf")
        let d = makeDownloader()
        let store = makeStore(d)
        let r = try XCTUnwrap(store.records.first)
        let it = try await store.downloadProjector(for: r)
        _ = try await store.delete(id: r.id)
        let end = await d.wait(id: it.id)
        XCTAssertEqual(end?.state, .cancelled)
    }

    func testFailedProjectorDownloadShowsFailedAndDownloadProjectorRetriesIt() async throws {
        try put("\(qwenDir)/Qwen_Qwen3.5-2B-Q4_K_S.gguf")
        let good = gguf(150_000)
        let server = try RangeServer(body: gguf(150_000).dropLast(8) + Data(count: 8))   // same size, wrong bytes: sha mismatch
        try await server.start(); defer { server.stop() }
        let d = makeDownloader()
        // a catalog whose projector is small enough for the fixture servers
        let cat = try ModelCatalog.decode(Data("""
        {"version":1,"defaultID":"bartowski/Qwen_Qwen3.5-2B-GGUF/Qwen_Qwen3.5-2B-Q4_K_S.gguf","entries":[{"model":"q","displayName":"Q","quant":"Q4_K_S",
        "hfRepo":"bartowski/Qwen_Qwen3.5-2B-GGUF","hfFilename":"Qwen_Qwen3.5-2B-Q4_K_S.gguf","params":1,"sizeBytes":10,"sha256":null,"minRamGB":1,
        "thinking":false,"chatTemplateHint":"","tags":[],"mmproj":{"hfRepo":"bartowski/Qwen_Qwen3.5-2B-GGUF","hfFilename":"mmproj-Qwen_Qwen3.5-2B-f16.gguf",
        "sizeBytes":\(good.count),"sha256":"\(sha(good))"}}]}
        """.utf8))
        let store = makeStore(d, catalog: cat)
        let rec = try XCTUnwrap(store.records.first)
        let first = try await store.downloadProjector(for: rec, from: server.url())
        XCTAssertEqual(first.id, rec.mmprojDownloadID)
        let failed = await d.wait(id: first.id)
        guard case .failed = failed?.state else { return XCTFail("expected a failed download, got \(String(describing: failed?.state))") }
        let after = try XCTUnwrap(store.record(id: rec.id))
        XCTAssertEqual(store.projectorStatus(for: after), .failed)
        XCTAssertEqual((store.json["models"] as? [[String: Any]])?.first?["projectorStatus"] as? String, "failed")
        // retry: the same call on the installed model, now against a server with the right bytes
        let ok = try RangeServer(body: good)
        try await ok.start(); defer { ok.stop() }
        let again = try await store.downloadProjector(for: after, from: ok.url())
        XCTAssertFalse(again.state.isTerminal, "a failed row is replaced by a new download")
        let done = await d.wait(id: again.id)
        XCTAssertEqual(done?.state, .done)
        XCTAssertEqual(store.projectorStatus(for: try XCTUnwrap(store.record(id: rec.id))), .downloaded)
        // idempotent once downloaded: a finished row, no new request
        let n = ok.rangeHeaders.count
        let third = try await store.downloadProjector(for: try XCTUnwrap(store.record(id: rec.id)))
        XCTAssertEqual(third.state, .done)
        XCTAssertEqual(ok.rangeHeaders.count, n)
    }

    // MARK: Settings HF download (BrainSettingsModel)

    func testHFDownloadFromTheBrowserCarriesTheDefaultProjector() async throws {
        let treeURL = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "bartowski_Qwen_Qwen3.5-2B-GGUF", withExtension: "json"))
        let body = try Data(contentsOf: treeURL)
        HFStubProtocol.handler = { _ in (200, [:], body) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [HFStubProtocol.self]
        let hf = HFClient(session: URLSession(configuration: cfg), keychain: Keychain(service: "test.hf.v01"))
        let files = ModelFileStore(root: root)
        let d = ModelDownloader(store: files, setIdleTimerDisabled: { _ in }, persistQueue: false)
        let settings = SettingsStore(fileURL: tmp.appendingPathComponent("settings.json"), keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        let model = BrainSettingsModel(settings: settings, store: makeStore(d), downloader: d, hf: hf, llm: { nil })
        await model.openRepo("bartowski/Qwen_Qwen3.5-2B-GGUF")
        XCTAssertEqual(Set(model.hfProjectors.map(\.path)), ["mmproj-Qwen_Qwen3.5-2B-bf16.gguf", "mmproj-Qwen_Qwen3.5-2B-f16.gguf"])
        XCTAssertTrue(model.hfFiles.allSatisfy { !$0.isMMProj }, "projectors are not listed as models")
        let pick = try XCTUnwrap(model.hfFiles.first { $0.path == "Qwen_Qwen3.5-2B-Q4_K_M.gguf" })
        model.downloadHF(repo: "bartowski/Qwen_Qwen3.5-2B-GGUF", file: pick)
        let row = try XCTUnwrap(d.item("bartowski/Qwen_Qwen3.5-2B-GGUF/Qwen_Qwen3.5-2B-Q4_K_M.gguf"))
        XCTAssertEqual(row.spec.companions?.map(\.file), ["mmproj-Qwen_Qwen3.5-2B-f16.gguf"])
        XCTAssertEqual(row.spec.companions?.first?.size, 668_227_136)
        d.cancel(id: row.id)
    }

    // MARK: Download chaining

    private func gguf(_ n: Int) -> Data {
        var d = Data("GGUF".utf8)
        var x: UInt64 = 0x9E3779B97F4A7C15
        while d.count < n { x = x &* 6364136223846793005 &+ 1442695040888963407; withUnsafeBytes(of: x) { d.append(contentsOf: $0) } }
        return d
    }
    private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    func testProjectorDownloadsAfterItsModelAndIsPairedBySha() async throws {
        let model = gguf(300_000), proj = gguf(200_000)
        let ms = try RangeServer(body: model), ps = try RangeServer(body: proj)
        try await ms.start(); try await ps.start()
        defer { ms.stop(); ps.stop() }
        let p = DownloadSpec(repo: "acme/vis", file: "mmproj-F16.gguf", size: Int64(proj.count), sha256: sha(proj), url: ps.url())
        let m = DownloadSpec(repo: "acme/vis", file: "vis-Q4_K_M.gguf", size: Int64(model.count), sha256: sha(model), url: ms.url(), companions: [p])
        let d = makeDownloader()
        let store = makeStore(d, observe: true)
        d.enqueue(m)
        XCTAssertEqual(d.item(p.id), nil, "the projector is queued only when the model is done")
        _ = await d.wait(id: m.id)
        let pend = d.item(p.id)
        XCTAssertNotNil(pend, "the finished model queued its projector")
        let end = await d.wait(id: p.id)
        XCTAssertEqual(end?.state, .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("hf/acme/vis/mmproj-F16.gguf").path))
        let rec = try XCTUnwrap(store.record(fileName: "vis-Q4_K_M.gguf"), "the finished model got a record paired with its queued projector")
        XCTAssertEqual(rec.mmprojRelativePath, "hf/acme/vis/mmproj-F16.gguf")
        XCTAssertEqual(rec.mmprojSHA256, sha(proj))
        XCTAssertEqual(store.projectorStatus(for: rec), .downloaded)
        XCTAssertEqual(store.records.count, 1, "the projector did not become a model")
    }

    func testCancelledModelDoesNotChainItsProjector() async throws {
        let model = gguf(2_000_000), proj = gguf(100_000)
        let ms = try RangeServer(body: model); ms.slowMs = 40
        let ps = try RangeServer(body: proj)
        try await ms.start(); try await ps.start()
        defer { ms.stop(); ps.stop() }
        let p = DownloadSpec(repo: "acme/vis", file: "mmproj-F16.gguf", size: Int64(proj.count), sha256: sha(proj), url: ps.url())
        let m = DownloadSpec(repo: "acme/vis", file: "vis-Q4_K_M.gguf", size: Int64(model.count), sha256: sha(model), url: ms.url(), companions: [p])
        let d = makeDownloader()
        d.enqueue(m)
        try await Task.sleep(for: .milliseconds(300))
        d.cancel(id: m.id)
        let end = await d.wait(id: m.id)
        XCTAssertEqual(end?.state, .cancelled)
        XCTAssertNil(d.item(p.id))
        XCTAssertTrue(ps.rangeHeaders.isEmpty, "the projector was never requested")
    }

    // MARK: Fit

    func testFitCountsTheProjectorAndEncoderBufferOnlyForVision() throws {
        let e = ModelCatalog.bundled.defaultEntry
        let text = ModelCatalog.estimate(e), vision = ModelCatalog.estimate(e, withVision: true)
        XCTAssertEqual(text.projectorBytes, 0)
        XCTAssertEqual(vision.projectorBytes, 668_227_136)
        XCTAssertEqual(vision.encoderBytes, MemoryEstimator.visionEncoderBufferBytes)
        XCTAssertEqual(vision.totalBytes, text.totalBytes + 668_227_136 + MemoryEstimator.visionEncoderBufferBytes)
        XCTAssertEqual(vision.footprintBytes, text.footprintBytes, "the load-delta part stays comparable with the measured value")
        // a text-only entry is unchanged by asking for vision
        let t = try XCTUnwrap(ModelCatalog.bundled.entries.first { $0.mmproj == nil })
        XCTAssertEqual(ModelCatalog.estimate(t, withVision: true).totalBytes, ModelCatalog.estimate(t).totalBytes)
        // the verdict moves: a ceiling that fits the text model alone but not model + projector + encoder
        let need = text.totalBytes, extra = vision.totalBytes - need
        let ceiling = UInt64(Double(need) / ModelFit.fitsFraction) + extra / 2
        XCTAssertEqual(ModelCatalog.fit(e, ceilingBytes: ceiling).verdict, .fits)
        XCTAssertNotEqual(ModelCatalog.fit(e, ceilingBytes: ceiling, withVision: true).verdict, .fits)
        XCTAssertEqual(ModelCatalog.fit(e, ceilingBytes: ceiling, withVision: true).needBytes, vision.totalBytes)
    }

    func testClassifyWithVisionUsesTheResolutionsProjectorSize() {
        let r = ModelResolver.resolve(ModelCatalog.bundled.defaultEntry.hfFilename)
        XCTAssertEqual(r.projectorBytes, 668_227_136)
        let text = ModelFit.classify(r, nCtx: 2048, residentLLMBytes: 0)
        let vis = ModelFit.classify(r, nCtx: 2048, residentLLMBytes: 0, withVision: true)
        XCTAssertEqual(vis.needMB - text.needMB, MemoryBudget.mb(668_227_136 + MemoryEstimator.visionEncoderBufferBytes), accuracy: 1.5)
    }
}
