import CryptoKit
import XCTest
@testable import Volocal

// target: sim (the pack catalog, download, install and removal over a stand-in server: no model, audio or performance dependency)

/// The packs layer end to end on the Simulator: a catalog served as data, a pack downloaded by the real `ModelDownloader` from a stand-in GitHub
/// release address, installed by the real store, and removed.
@MainActor
final class KnowledgePacksTests: XCTestCase {
    private let env = KnowledgeTestEnv()
    private var cleanup: [() -> Void] = []

    override func tearDown() {
        for c in cleanup { c() }
        cleanup = []
        env.cleanUp()
        super.tearDown()
    }

    // MARK: Helpers

    private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    private func entry(_ id: String, title: String? = nil, bytes: Data, articles: Int = 2, installed: Int64 = 5_000_000, sha256: String? = nil,
                       model: String = EmbedderModel.modelID, version: String = EmbedderModel.sha256, dim: Int = EmbedderModel.dims, format: Int = 1,
                       url: String? = nil) -> [String: Any] {
        ["id": id, "title": title ?? id.capitalized, "articles": articles, "downloadBytes": bytes.count, "installedBytes": installed,
         "sha256": sha256 ?? sha(bytes), "formatVersion": format, "modelName": model, "modelVersion": version, "vectorSize": dim,
         "dataDate": "2026-12-27", "url": url ?? "https://github.com/threadedstack/volocal-knowledge/releases/download/packs-v1/\(id).vkp"]
    }

    private func catalogData(_ entries: [[String: Any]], format: Int = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["format": format, "packs": entries])
    }

    private struct Rig {
        var packs: KnowledgePacks
        var store: TimelineStore
        var files: ModelFileStore
        var settings: SettingsStore
        var downloader: ModelDownloader
    }

    /// Packs over a temp store, a downloader that reaches the stand-in release address, and a catalog the test hands out (`nil` = no connection).
    private func rig(catalog: Data?, offer: KnowledgeOffer = .notShown) async throws -> Rig {
        let dir = env.tempDir()
        let files = ModelFileStore(root: dir.appendingPathComponent("models"))
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [GitHubRedirectStub.self]
        let downloader = ModelDownloader(store: files, freeForPreflight: { 10_000_000_000 }, freeRaw: { 10_000_000_000 }, sessionConfig: cfg,
                                         tokenProvider: { nil }, setIdleTimerDisabled: { _ in }, persistQueue: false,
                                         progressInterval: .milliseconds(30), retryDelay: { _ in .milliseconds(10) }, reserveCheckBytes: 256 * 1024)
        let store = TimelineStore.knowledge(url: dir.appendingPathComponent("knowledge/knowledge.sqlite"))
        let settings = SettingsStore(fileURL: dir.appendingPathComponent("settings.json"), keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        settings.knowledgeOffer = offer
        let packs = KnowledgePacks(store: store, downloader: downloader, settings: settings, fetch: { _ in
            guard let catalog else { throw URLError(.notConnectedToInternet) }
            return catalog
        })
        await packs.start()
        return Rig(packs: packs, store: store, files: files, settings: settings, downloader: downloader)
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ cond: () async -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if await cond() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func fixtureBytes(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "vkp"), "\(name).vkp missing from the test bundle")
        return try Data(contentsOf: url)
    }

    private func generatedBytes(_ id: String, _ articles: [KnowledgeTestPack.Article]) throws -> Data {
        try Data(contentsOf: try env.packFile(id, articles))
    }

    // MARK: Catalog

    func testCatalogKeepsWellFormedEntriesAndDropsTheRest() throws {
        let good = Data("SQLite format 3\0 some bytes".utf8)
        let entries: [[String: Any]] = [
            entry("general", bytes: good),
            entry("../evil", bytes: good),                                       // not a plain file name
            entry("shortsum", bytes: good, sha256: "abc"),                       // checksum is not 64 hex digits
            entry("plainhttp", bytes: good, url: "http://example.com/x.vkp"),    // not https
            entry("mathematics", bytes: good),
            entry("general", bytes: good),                                       // the same id twice
            ["id": "broken"],                                                    // missing fields
        ]
        let catalog = try PackCatalog.parse(try catalogData(entries))
        XCTAssertEqual(catalog.packs.map(\.id), ["general", "mathematics"])
        XCTAssertThrowsError(try PackCatalog.parse(try catalogData(entries, format: 2)))
    }

    func testRowsShowBothSizesBeforeDownloadAndKeepTheCatalogsOrder() async throws {
        let a = try generatedBytes("general", KnowledgeTestPack.science), b = try generatedBytes("mathematics", KnowledgeTestPack.history)
        let r = try await rig(catalog: try catalogData([entry("general", title: "General", bytes: a, installed: 561_512_448),
                                                        entry("mathematics", title: "Mathematics", bytes: b)]))
        await r.packs.refreshCatalog()
        XCTAssertEqual(r.packs.catalogState, .loaded)
        let rows = r.packs.rows
        XCTAssertEqual(rows.map(\.id), ["general", "mathematics"])
        XCTAssertEqual(rows[0].downloadBytes, Int64(a.count))
        XCTAssertEqual(rows[0].installedBytes, 561_512_448)
        XCTAssertNil(rows[0].phase)
        XCTAssertFalse(rows[0].installed)
        let line = KnowledgeCopy.detail(rows[0])
        XCTAssertTrue(line.contains(KnowledgePacks.sizeText(Int64(a.count)) + " download"), line)
        XCTAssertTrue(line.contains(KnowledgePacks.sizeText(561_512_448) + " on this iPhone"), line)
        XCTAssertTrue(line.contains("2 articles"), line)
    }

    func testPackOfAnotherModelFormatOrVectorSizeIsNotUsableAndCannotBeDownloaded() async throws {
        let b = try generatedBytes("p", KnowledgeTestPack.science)
        let entries = [entry("other-model", bytes: b, model: "other-model"), entry("other-version", bytes: b, version: String(repeating: "0", count: 64)),
                       entry("other-size", bytes: b, dim: 768), entry("other-format", bytes: b, format: 2), entry("usable", bytes: b)]
        let r = try await rig(catalog: try catalogData(entries))
        await r.packs.refreshCatalog()
        let byID = Dictionary(uniqueKeysWithValues: r.packs.rows.map { ($0.id, $0) })
        for id in ["other-model", "other-version", "other-size", "other-format"] {
            XCTAssertNotNil(byID[id]?.unusable, id)
            r.packs.download(id)
            XCTAssertNil(r.packs.phases[id], "\(id) must not start")
        }
        XCTAssertTrue(r.downloader.downloads.isEmpty)
        XCTAssertNil(byID["usable"]?.unusable)
    }

    func testWithoutAConnectionTheListIsTheInstalledPacksWithRemove() async throws {
        let r = try await rig(catalog: nil)
        try await r.store.open()
        _ = try await r.store.installPack(file: try env.packFile("science", KnowledgeTestPack.science))
        await r.packs.refreshInstalled()
        await r.packs.refreshCatalog()
        guard case .failed = r.packs.catalogState else { return XCTFail("catalog state \(r.packs.catalogState)") }
        XCTAssertEqual(r.packs.rows.map(\.id), ["science"])
        XCTAssertTrue(r.packs.rows[0].installed)
        r.packs.remove("science")
        try await waitUntil("removal") { r.packs.installed.isEmpty && r.packs.phases["science"] == nil }
        XCTAssertTrue(r.packs.rows.isEmpty)
    }

    func testFilterNarrowsTheListByTitleAndClearingShowsAll() async throws {
        let b = try generatedBytes("p", KnowledgeTestPack.science)
        let titles = ["General", "People", "Philosophy and religion", "Physical sciences", "Mathematics"]
        let r = try await rig(catalog: try catalogData(titles.map { entry($0.lowercased().replacingOccurrences(of: " ", with: "-"), title: $0, bytes: b) }))
        await r.packs.refreshCatalog()
        XCTAssertEqual(r.packs.visibleRows.count, 5)
        r.packs.filter = "ph"
        XCTAssertEqual(r.packs.visibleRows.map(\.title), ["Philosophy and religion", "Physical sciences"])
        r.packs.filter = "MATH"
        XCTAssertEqual(r.packs.visibleRows.map(\.title), ["Mathematics"])
        r.packs.filter = "  "
        XCTAssertEqual(r.packs.visibleRows.count, 5)
        r.packs.filter = "zzz"
        XCTAssertTrue(r.packs.visibleRows.isEmpty)
        r.packs.filter = ""
        XCTAssertEqual(r.packs.visibleRows.count, 5)
    }

    // MARK: Download, install, remove

    func testDownloadInstallMakesTheFactsSearchableAndRemoveTakesThemAway() async throws {
        let bytes = try generatedBytes("science", KnowledgeTestPack.science)
        GitHubRedirectStub.body = bytes
        let r = try await rig(catalog: try catalogData([entry("science", title: "Science", bytes: bytes)]))
        await r.packs.refreshCatalog()
        let sizeBefore = await r.store.fileSize()
        r.packs.download("science")
        XCTAssertNotNil(r.packs.phases["science"], "the row shows progress at once")
        try await waitUntil("install") { r.packs.installed.contains { $0.id == "science" && $0.isReady } && r.packs.phases["science"] == nil }

        XCTAssertTrue(r.packs.rows[0].installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.files.packsDirectory.appendingPathComponent("science.vkp").path), "the pack file is gone after the install")
        let search = KnowledgeSearch(store: r.store, embedder: FakeKnowledgeEmbedder(), cut: 0.3)
        let found = try await search.search("Why is Mars called the Red Planet?")
        XCTAssertEqual(found.first?.title, "Mars")

        let sizeInstalled = await r.store.fileSize()
        XCTAssertGreaterThan(sizeInstalled, sizeBefore)
        r.packs.remove("science")
        try await waitUntil("removal") { r.packs.installed.isEmpty && r.packs.phases["science"] == nil }
        do { _ = try await search.search("Why is Mars called the Red Planet?"); XCTFail("with no pack installed the search has nothing to look in") } catch {
            XCTAssertEqual(String(describing: error), "no knowledge pack is installed")
        }
        for table in ["search", "vectors", "articles", "packs"] {
            let n = await r.store.count(table)
            XCTAssertEqual(n, 0, "\(table) rows left")
        }
        let sizeAfter = await r.store.fileSize()
        XCTAssertLessThan(sizeAfter, sizeInstalled, "the freed space goes back")
    }

    func testTheRealFixturePackDownloadsAndInstallsWithItsCounts() async throws {
        let bytes = try fixtureBytes("knowledge-fixture")
        GitHubRedirectStub.body = bytes
        let r = try await rig(catalog: try catalogData([entry("knowledge-fixture", bytes: bytes, articles: 5)]))
        await r.packs.refreshCatalog()
        r.packs.download("knowledge-fixture")
        try await waitUntil("install") { r.packs.installed.contains { $0.id == "knowledge-fixture" && $0.isReady } && r.packs.phases["knowledge-fixture"] == nil }
        let p = try XCTUnwrap(r.packs.installed.first)
        XCTAssertEqual(p.passages, 865)
        XCTAssertEqual(p.articles, 5)
        let n = await r.store.count("search")
        XCTAssertEqual(n, 865)
    }

    func testAFileThatIsNotTheCatalogsPackFailsAndInstallsNothing() async throws {
        let real = try generatedBytes("science", KnowledgeTestPack.science)
        var tampered = real; tampered[tampered.count - 1] ^= 0xFF
        GitHubRedirectStub.body = tampered
        let r = try await rig(catalog: try catalogData([entry("science", bytes: real)]))
        await r.packs.refreshCatalog()
        r.packs.download("science")
        try await waitUntil("failure") { if case .failed = r.packs.phases["science"] { return true } else { return false } }
        XCTAssertTrue(r.packs.installed.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.files.packsDirectory.appendingPathComponent("science.vkp").path))
        // Not a SQLite file at all: refused by its header, with the same outcome.
        let junk = Data(repeating: 0x41, count: 4096)
        GitHubRedirectStub.body = junk
        let r2 = try await rig(catalog: try catalogData([entry("junk", bytes: junk)]))
        await r2.packs.refreshCatalog()
        r2.packs.download("junk")
        try await waitUntil("failure") { if case .failed = r2.packs.phases["junk"] { return true } else { return false } }
        XCTAssertEqual(r2.downloader.item("knowledge/junk.vkp")?.error, .badMagic)
    }

    func testAPackFileLeftByAKillIsInstalledAtTheNextStart() async throws {
        let r = try await rig(catalog: nil)
        let left = r.files.packsDirectory.appendingPathComponent("science.vkp")
        try FileManager.default.createDirectory(at: r.files.packsDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try env.packFile("science", KnowledgeTestPack.science), to: left)
        await r.packs.start()
        try await waitUntil("install") { r.packs.installed.contains { $0.id == "science" && $0.isReady } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: left.path))
    }

    func testPackFilesAreInTheirOwnDirectoryAndNeverListedAsModelsOrUnderBrain() async throws {
        let bytes = try generatedBytes("science", KnowledgeTestPack.science)
        GitHubRedirectStub.body = bytes
        let r = try await rig(catalog: try catalogData([entry("science", bytes: bytes)]))
        // Hold the file in place: a pack spec that is queued on its own, so the finished file can be looked at before the install takes it.
        let spec = DownloadSpec(repo: "knowledge", file: "science.vkp", size: Int64(bytes.count), sha256: sha(bytes),
                                url: URL(string: "https://github.com/threadedstack/volocal-knowledge/releases/download/packs-v1/science.vkp")!, kind: .pack)
        XCTAssertEqual(r.files.finalURL(spec), r.files.packsDirectory.appendingPathComponent("science.vkp"))
        XCTAssertTrue(r.files.packsDirectory.path.hasPrefix(r.files.root.path))
        XCTAssertFalse(ModelFileStore.validPackFile("../x.vkp"))
        XCTAssertFalse(ModelFileStore.validPackFile("a/b.vkp"))
        XCTAssertFalse(ModelFileStore.validPackFile("A.vkp"))
        XCTAssertFalse(ModelFileStore.validPackFile(".vkp"))
        XCTAssertTrue(ModelFileStore.validPackFile("society-and-social-sciences.vkp"))
        try FileManager.default.createDirectory(at: r.files.packsDirectory, withIntermediateDirectories: true)
        try bytes.write(to: r.files.packsDirectory.appendingPathComponent("science.vkp.tmp"))
        XCTAssertTrue(r.files.scan().isEmpty, "a pack file is not a model file")
        let model = BrainSettingsModel(settings: r.settings, store: LocalModelStore(files: r.files, file: env.tempDir().appendingPathComponent("m.json"),
                                       readMeta: { _, _ in throw GGUFError.badMagic }, cachedMeta: { _ in nil }, forgetActive: { _ in }),
                                       downloader: r.downloader, llm: { nil })
        XCTAssertTrue(model.downloads.isEmpty)
        r.downloader.enqueue(spec)
        let finished = await r.downloader.wait(id: spec.id)
        XCTAssertEqual(finished?.state, .done)
        XCTAssertEqual(r.downloader.downloads.count, 1)
        XCTAssertTrue(model.downloads.isEmpty, "a pack's download is not listed under Brain")
    }

    // MARK: First launch

    func testTheFirstLaunchOfferDownloadsGeneralWhenTheSwitchIsOnAndEndsFinished() async throws {
        let bytes = try generatedBytes("general", KnowledgeTestPack.science)
        GitHubRedirectStub.body = bytes
        let r = try await rig(catalog: try catalogData([entry("general", title: "General", bytes: bytes)]), offer: .on)
        await r.packs.runFirstLaunchOffer()
        try await waitUntil("General installed") { r.packs.installed.contains { $0.id == "general" && $0.isReady } && r.settings.knowledgeOffer == .finished }
        // Removing General later does not bring the offer back.
        r.packs.remove("general")
        try await waitUntil("removal") { r.packs.installed.isEmpty }
        await r.packs.runFirstLaunchOffer()
        XCTAssertNil(r.packs.phases["general"])
        XCTAssertTrue(r.downloader.downloads.filter { $0.state != .done }.isEmpty)
    }

    func testNoOfferForAnAppThatNeverShowedTheFirstLaunchScreenOrWithTheSwitchOff() async throws {
        let bytes = try generatedBytes("general", KnowledgeTestPack.science)
        for offer in [KnowledgeOffer.notShown, .off] {
            let r = try await rig(catalog: try catalogData([entry("general", bytes: bytes)]), offer: offer)
            await r.packs.runFirstLaunchOffer()
            XCTAssertTrue(r.downloader.downloads.isEmpty, "\(offer)")
            XCTAssertEqual(r.packs.catalogState, .idle, "\(offer): no request is made")
        }
    }

    func testOfflineFirstLaunchLeavesTheOfferStandingForTheNextStart() async throws {
        let r = try await rig(catalog: nil, offer: .on)
        await r.packs.runFirstLaunchOffer()
        XCTAssertEqual(r.settings.knowledgeOffer, .on)
        XCTAssertTrue(r.downloader.downloads.isEmpty)
    }

    func testCancellingTheOfferedDownloadTurnsTheOfferOff() async throws {
        let bytes = try generatedBytes("general", KnowledgeTestPack.science)
        let r = try await rig(catalog: try catalogData([entry("general", bytes: bytes)]), offer: .on)
        await r.packs.refreshCatalog()
        r.packs.download("general")
        r.packs.cancel("general")
        try await waitUntil("cancel") { r.settings.knowledgeOffer == .off }
        XCTAssertNil(r.packs.phases["general"])
    }

    func testAFileLeftForAnInstalledPackIsNotInstalledOverIt() async throws {
        let r = try await rig(catalog: nil)
        try await r.store.open()
        try await r.store.installPack(file: try env.packFile("science", KnowledgeTestPack.science))
        await r.packs.refreshInstalled()
        let rowsBefore = await r.store.count("search")
        let left = r.files.packsDirectory.appendingPathComponent("science.vkp")
        try FileManager.default.createDirectory(at: r.files.packsDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try env.packFile("science", KnowledgeTestPack.science), to: left)
        await r.packs.start()
        try await waitUntil("file dropped") { !FileManager.default.fileExists(atPath: left.path) }
        let rowsAfter = await r.store.count("search")
        XCTAssertEqual(rowsAfter, rowsBefore)
        XCTAssertEqual(r.packs.installed.count, 1)
    }

    func testCancellingAnInstallLeavesNothingAndDeletesTheFile() async throws {
        let r = try await rig(catalog: nil)
        let left = r.files.packsDirectory.appendingPathComponent("science.vkp")
        try FileManager.default.createDirectory(at: r.files.packsDirectory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try env.packFile("science", KnowledgeTestPack.science), to: left)
        await r.packs.start()           // starts the install of the left file
        r.packs.cancel("science")
        try await waitUntil("settled") { r.packs.phases["science"] == nil && !FileManager.default.fileExists(atPath: left.path) }
        // Cancelled before it ended, or finished first: either way no half-installed rows are left.
        for p in await (try? r.store.installedPacks()) ?? [] { XCTAssertTrue(p.isReady) }
    }

    func testAHugeCatalogSizeIsRefusedForSpaceNotATrap() async throws {
        let r = try await rig(catalog: nil)
        let spec = DownloadSpec(repo: "knowledge", file: "huge.vkp", size: Int64.max, sha256: String(repeating: "a", count: 64),
                                url: URL(string: "https://github.com/threadedstack/volocal-knowledge/releases/download/packs-v1/huge.vkp")!, kind: .pack, installBytes: Int64.max)
        XCTAssertEqual(ModelDownloader.preflightNeed(size: Int64.max, have: 0, installBytes: Int64.max), Int64.max)
        r.downloader.enqueue(spec)
        let it = await r.downloader.wait(id: spec.id)
        guard case .failed(.diskFull) = it?.state else { return XCTFail("state \(String(describing: it?.state))") }
    }

    func testAPackWithARowInTheStoreIsNeverOfferedForDownload() async throws {
        let b = try generatedBytes("p", KnowledgeTestPack.science)
        let r = try await rig(catalog: try catalogData([entry("science", bytes: b)]))
        await r.packs.refreshCatalog()
        var row = try XCTUnwrap(r.packs.rows.first)
        XCTAssertFalse(row.inStore)
        r.packs.seedForTests(catalog: r.packs.catalog, installed: [InstalledKnowledgePack(id: "science", title: "Science", articles: 2, passages: 4, downloadBytes: 1, installedBytes: 2,
                                                                                   dataDate: "x", state: "installing", passageBlock: 1...4, articleBlock: 1...2)])
        row = try XCTUnwrap(r.packs.rows.first)
        XCTAssertTrue(row.inStore)
        XCTAssertFalse(row.installed)
        r.packs.download("science")
        XCTAssertNil(r.packs.phases["science"], "no download starts for a pack that has a row")
    }
}
