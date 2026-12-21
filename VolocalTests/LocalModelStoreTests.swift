import XCTest
@testable import Volocal

@MainActor
final class FakeHost: ActiveModelHost {
    var active: String?
    var activated: [String] = []
    var unloaded = 0
    var activeModelFile: String? { active }
    func unloadActive() { unloaded += 1; active = nil }
    func activate(path: String) async throws { activated.append(path); active = (path as NSString).lastPathComponent }
}

// target: sim
@MainActor
final class LocalModelStoreTests: XCTestCase {
    private var tmp: URL!
    private var root: URL!
    private var incoming: URL!
    private var defaultPath: String?

    override func setUp() async throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("d04-\(UUID().uuidString)")
        root = tmp.appendingPathComponent("models")
        incoming = tmp.appendingPathComponent("incoming")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: tmp) }

    private func gguf(_ name: String, data: Data? = nil) throws -> URL {
        let u = incoming.appendingPathComponent(name)
        try (data ?? GGUFBuilder.unknownArch().build()).write(to: u)
        return u
    }

    private func store(free: Int64 = .max / 2, meta: GGUFMetadata? = nil) -> LocalModelStore {
        let m = meta ?? GGUFMetadata(name: "fixture", arch: "llama", nParams: 260_000, sizeBytes: 0, nCtxTrain: 512, chatTemplate: nil,
                                     bosToken: nil, eosToken: nil, recommendedSampling: [:], tensorCount: 0, version: 3)
        return LocalModelStore(files: ModelFileStore(root: root), file: tmp.appendingPathComponent("models.json"),
                               readMeta: { _, _ in m }, cachedMeta: { _ in nil }, freeSpace: { free },
                               defaultModelPath: { [unowned self] in self.defaultPath }, forgetActive: { _ in })
    }

    func testSanitizeStripsTraversalAndUnsafeCharacters() {
        XCTAssertEqual(LocalModelStore.sanitize("../../etc/passwd.gguf"), "passwd.gguf")
        XCTAssertEqual(LocalModelStore.sanitize("..\\..\\evil.gguf"), "evil.gguf")
        XCTAssertEqual(LocalModelStore.sanitize(".hidden"), "hidden.gguf")
        XCTAssertEqual(LocalModelStore.sanitize("My Model (Q4) é.GGUF"), "My_Model_(Q4)__.gguf")
        XCTAssertEqual(LocalModelStore.sanitize("///"), "model.gguf")
        XCTAssertEqual(LocalModelStore.sanitize(String(repeating: "a", count: 300) + ".gguf").count, 125)
    }

    func testImportCopiesValidatesRecordsAndRenamesCollisions() async throws {
        let s = store()
        let src = try gguf("tiny.gguf")
        let a = try await s.importModel(from: src)
        XCTAssertEqual(a.relativePath, "local/tiny.gguf")
        XCTAssertEqual(a.origin, .local)
        XCTAssertEqual(a.params, 260_000)
        XCTAssertEqual(a.ggufMeta?.nCtxTrain, 512)
        XCTAssertEqual(a.sizeBytes, Int64(GGUFBuilder.unknownArch().build().count))
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.path), "the source is never touched")
        let b = try await s.importModel(from: src)
        XCTAssertEqual(b.relativePath, "local/tiny-1.gguf")
        XCTAssertEqual(s.records.count, 2)
        XCTAssertEqual(s.totalBytes, a.sizeBytes + b.sizeBytes)
        // Records persist with relative paths only.
        let again = LocalModelStore(files: ModelFileStore(root: root), file: tmp.appendingPathComponent("models.json"), cachedMeta: { _ in nil })
        XCTAssertEqual(Set(again.records.map(\.relativePath)), ["local/tiny.gguf", "local/tiny-1.gguf"])
        XCTAssertFalse(try String(contentsOf: tmp.appendingPathComponent("models.json")).contains(tmp.path))
    }

    func testImportRejectsNonGGUFBeforeCopyingAndLeavesNothingBehind() async throws {
        let s = store()
        let text = try gguf("fake.gguf", data: Data("hello this is just text, not a model".utf8))
        do { _ = try await s.importModel(from: text); XCTFail("accepted a text file") }
        catch { XCTAssertEqual(error as? ModelStoreError, .notAGGUF); XCTAssertEqual("\(error)", "not a GGUF file (bad magic)") }
        // Valid magic but a corrupt body is rejected by the validator and cleaned up.
        var b = GGUFBuilder.unknownArch(); b.kvCountOverride = 1 << 60
        let corrupt = try gguf("corrupt.gguf", data: b.build())
        do { _ = try await s.importModel(from: corrupt); XCTFail("accepted a corrupt GGUF") }
        catch { guard case .invalid = error as? ModelStoreError else { return XCTFail("\(error)") } }
        XCTAssertTrue(s.records.isEmpty)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("local").path)) ?? [], [])
    }

    func testImportEnforcesFreeSpaceAndOptionalSha() async throws {
        let src = try gguf("m.gguf")
        do { _ = try await store(free: 1000).importModel(from: src); XCTFail("ignored low disk") }
        catch { guard case .notEnoughSpace = error as? ModelStoreError else { return XCTFail("\(error)") } }
        let s = store()
        do { _ = try await s.importModel(from: src, verifySHA256: String(repeating: "0", count: 64)); XCTFail("accepted a wrong hash") }
        catch { guard case .checksumMismatch = error as? ModelStoreError else { return XCTFail("\(error)") } }
        XCTAssertTrue(s.records.isEmpty)
        let good = try await s.importModel(from: src)
        let ok = try await s.importModel(from: src, verifySHA256: good.sha256!.uppercased())
        XCTAssertEqual(ok.verified, true)
    }

    func testSafeURLRejectsTraversalSymlinksAndDirectories() throws {
        let file = root.appendingPathComponent("local/ok.gguf")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: file)
        XCTAssertNotNil(LocalModelStore.safeURL(relativePath: "local/ok.gguf", root: root))
        for bad in ["../ok.gguf", "local/../../x.gguf", "/etc/passwd.gguf", "local//ok.gguf", "local/ok.txt", "", "local/./ok.gguf"] {
            XCTAssertNil(LocalModelStore.safeURL(relativePath: bad, root: root), bad)
        }
        let outside = tmp.appendingPathComponent("outside.gguf")
        try Data("GGUF".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("local/link.gguf"), withDestinationURL: outside)
        XCTAssertNil(LocalModelStore.safeURL(relativePath: "local/link.gguf", root: root), "symlinks are never followed")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("local/dir.gguf"), withIntermediateDirectories: true)
        XCTAssertNil(LocalModelStore.safeURL(relativePath: "local/dir.gguf", root: root), "directories are not models")
    }

    func testDeleteActiveUnloadsAndFallsBackToDefault() async throws {
        let s = store()
        let host = FakeHost()
        s.host = host
        let a = try await s.importModel(from: try gguf("a.gguf"))
        let other = root.appendingPathComponent("hf/x/y/default.gguf")
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: other)
        defaultPath = other.path
        host.active = "a.gguf"
        // Leftovers of this model go with it; an orphan `.resume` is cleaned on refresh.
        for suffix in [".part", ".part.json", ".resume"] { FileManager.default.createFile(atPath: root.appendingPathComponent(a.relativePath).path + suffix, contents: Data("x".utf8)) }
        let out = try await s.delete(id: a.id)
        XCTAssertTrue(out.wasActive)
        XCTAssertEqual(host.unloaded, 1)
        XCTAssertEqual(host.activated, [other.path])
        XCTAssertEqual(out.fellBackTo, "default.gguf")
        XCTAssertEqual(out.freedBytes, a.sizeBytes)
        XCTAssertNil(s.record(id: a.id))
        XCTAssertEqual((try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("local").path)).filter { $0.hasPrefix("a.gguf") }, [])
    }

    func testDeleteInactiveLeavesLLMAloneAndUnknownOrUnsafeFails() async throws {
        let s = store()
        let host = FakeHost(); host.active = "other.gguf"; s.host = host
        let a = try await s.importModel(from: try gguf("a.gguf"))
        let out = try await s.delete(id: a.uiID)   // the control-id form resolves too
        XCTAssertFalse(out.wasActive)
        XCTAssertEqual(host.unloaded, 0)
        XCTAssertEqual(host.active, "other.gguf")
        do { _ = try await s.delete(id: "nope"); XCTFail() } catch { XCTAssertEqual(error as? ModelStoreError, .unknownModel("nope")) }
    }

    func testRefreshAdoptsDownloadsAndDropsVanishedFiles() throws {
        let hf = root.appendingPathComponent("hf/ggml-org/gemma-3-1b-it-GGUF/gemma-3-1b-it-Q4_K_M.gguf")
        try FileManager.default.createDirectory(at: hf.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: hf)
        let other = root.appendingPathComponent("hf/someone/repo/thing-Q8_0.gguf")
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: other)
        try Data("x".utf8).write(to: other.deletingLastPathComponent().appendingPathComponent("thing.gguf.resume"))
        try Data("{}".utf8).write(to: other.deletingLastPathComponent().appendingPathComponent("lost.gguf.part.json"))
        let s = store()
        XCTAssertEqual(Set(s.records.map(\.origin)), [.preset, .hf])
        XCTAssertEqual(s.record(fileName: "thing-Q8_0.gguf")?.id, "someone/repo/thing-Q8_0.gguf")
        XCTAssertEqual((try FileManager.default.contentsOfDirectory(atPath: other.deletingLastPathComponent().path)).sorted(), ["thing-Q8_0.gguf"])
        try FileManager.default.removeItem(at: other)
        s.refresh()
        XCTAssertEqual(s.records.count, 1)
    }
}
