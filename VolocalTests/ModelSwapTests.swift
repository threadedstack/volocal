import XCTest
@testable import Volocal

private struct LoadBoom: Error, LocalizedError { var errorDescription: String? { "boom" } }

/// Mirrors the provider's contract: a newer activation supersedes an older one (older throws CancellationError), the
/// old weights are released first, and a counter proves two models are never resident together.
@MainActor
private final class SwapHost: ModelSwapHost {
    var active: String?
    var size: UInt64 = 0
    var generation = 0
    var resident = 0
    var maxResident = 0
    var activated: [String] = []
    var delayMs: [String: Int] = [:]
    var failing: Set<String> = []
    var untrustedLoads: [String] = []
    /// Perception mode: the activation loads nothing (as `LLMManager` does).
    var skipsLoad = false
    var activeModelFile: String? { active }
    var modelSizeBytes: UInt64 { size }
    var prepared: [String] = []
    func prepareLoad(modelID: String) { prepared.append(modelID) }
    func unloadActive() { resident = 0; active = nil; size = 0 }
    func activate(path: String) async throws { try await activate(path: path, trusted: true) }
    func activate(path: String, trusted: Bool) async throws {
        let file = (path as NSString).lastPathComponent
        generation += 1
        let mine = generation
        activated.append(file)
        if !trusted { untrustedLoads.append(file) }
        if resident > 0 { resident -= 1; active = nil; size = 0 }
        if skipsLoad { return }
        try await Task.sleep(for: .milliseconds(delayMs[file] ?? 5))
        guard mine == generation else { throw CancellationError() }
        if failing.contains(file) { throw LoadBoom() }
        resident += 1; maxResident = max(maxResident, resident)
        active = file; size = 1000
    }
}

// target: sim
@MainActor
final class ModelSwapTests: XCTestCase {
    private var dir: URL!
    private var kcService: String!
    private var disk: Set<String> = []
    private var fits: [String: ModelFit] = [:]
    private var host: SwapHost!
    private var settings: SettingsStore!
    private var selector: ModelSelector!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("d06-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        kcService = "com.threadedstack.volocal.tests.\(UUID().uuidString)"
        settings = SettingsStore(fileURL: dir.appendingPathComponent("settings.json"), keychain: Keychain(service: kcService))
        host = SwapHost()
        disk = ["a.gguf", "b.gguf", "c.gguf", "big.gguf"]
        fits = ["big.gguf": .wontFit]
        selector = ModelSelector(settings: { [unowned self] in settings },
                                 resolve: { [unowned self] in resolution($0) },
                                 fit: { [unowned self] r, _ in fits[(r.path.map { ($0 as NSString).lastPathComponent }) ?? r.id] ?? .fits })
        selector.host = host
        host.active = "a.gguf"; host.size = 1000; host.resident = 1
        settings.activeModelID = "a.gguf"
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
        try? Keychain(service: kcService).delete(account: SettingsStore.accountAPIKey)
    }

    private func resolution(_ key: String) -> ModelResolution {
        let f = (key as NSString).lastPathComponent
        return ModelResolution(id: f, entry: ModelCatalog.bundled.defaultEntry, path: disk.contains(f) ? "/models/\(f)" : nil)
    }

    func testRapidSelectABCEndsAtCAndNeverTwoResident() async {
        host.delayMs = ["a.gguf": 80, "b.gguf": 80, "c.gguf": 10]
        async let one = selector.select("b.gguf")
        try? await Task.sleep(for: .milliseconds(20))
        async let two = selector.select("c.gguf")
        let (r1, r2) = await (one, two)
        XCTAssertEqual(r1, .superseded(id: "b.gguf"))
        guard case .selected(let id, _) = r2 else { return XCTFail("\(r2)") }
        XCTAssertEqual(id, "c.gguf")
        XCTAssertEqual(host.active, "c.gguf")
        XCTAssertEqual(settings.activeModelID, "c.gguf", "only the winner is persisted")
        XCTAssertEqual(settings.lastGoodModelID, "c.gguf")
        XCTAssertLessThanOrEqual(host.maxResident, 1, "never two models resident")
        XCTAssertEqual(selector.supersededCount, 1)
        XCTAssertNil(selector.pendingID)
    }

    func testThreeInARowLastWins() async {
        host.delayMs = ["a.gguf": 60, "b.gguf": 60, "c.gguf": 10]
        host.unloadActive(); host.active = nil
        async let x = selector.select("a.gguf")
        try? await Task.sleep(for: .milliseconds(10))
        async let y = selector.select("b.gguf")
        try? await Task.sleep(for: .milliseconds(10))
        async let z = selector.select("c.gguf")
        let rs = await [x, y, z]
        XCTAssertEqual(rs.map(\.name), ["superseded", "superseded", "selected"])
        XCTAssertEqual(host.active, "c.gguf")
        XCTAssertLessThanOrEqual(host.maxResident, 1)
    }

    func testFailureRevertsToThePreviousModelAndRetryWorks() async {
        host.failing = ["b.gguf"]
        let r = await selector.select("b.gguf")
        XCTAssertEqual(r, .failed(id: "b.gguf", reason: "boom", revertedTo: "a.gguf"))
        XCTAssertEqual(host.active, "a.gguf", "the previous model is back")
        XCTAssertEqual(host.prepared, ["b.gguf", "a.gguf"], "each model's own ctx/sampling is put in force before its load")
        XCTAssertEqual(settings.activeModelID, "a.gguf")
        XCTAssertEqual(selector.failure, ModelFailure(id: "b.gguf", reason: "boom"))
        XCTAssertNotNil(selector.notice)
        host.failing = []
        let again = await selector.retry()
        XCTAssertEqual(again?.name, "selected")
        XCTAssertEqual(host.active, "b.gguf")
        XCTAssertNil(selector.failure)
        XCTAssertNil(selector.notice)
    }

    func testALoadThatNeverReturnsTimesOutAndRevertsToThePreviousModel() async {
        host.delayMs = ["b.gguf": 5_000]
        selector.loadTimeout = 0.3
        let out = await selector.select("b.gguf")
        guard case .failed(let id, _, let back) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(id, "b.gguf")
        XCTAssertEqual(back, "a.gguf")
        XCTAssertEqual(settings.activeModelID, "a.gguf")
    }

    func testWontFitAndNotDownloadedAreRejectedWithoutUnloading() async {
        let loadsBefore = host.activated.count
        let big = await selector.select("big.gguf")
        XCTAssertEqual(big, .rejected(id: "big.gguf", reason: "wontFit"))
        XCTAssertEqual(big.json["error"] as? String, "wontFit")
        let none = await selector.select("nope.gguf")
        XCTAssertEqual(none, .rejected(id: "nope.gguf", reason: "notDownloaded"))
        XCTAssertEqual(host.activated.count, loadsBefore, "nothing was touched")
        XCTAssertEqual(host.active, "a.gguf")
        XCTAssertEqual(settings.activeModelID, "a.gguf")
    }

    func testSelectingTheResidentModelIsANoOpUnlessForced() async {
        let r = await selector.select("a.gguf")
        XCTAssertEqual(r, .already(id: "a.gguf"))
        XCTAssertTrue(host.activated.isEmpty)
        let f = await selector.select("a.gguf", force: true)
        XCTAssertEqual(f.name, "selected")
        XCTAssertEqual(host.activated, ["a.gguf"])
    }

    // MARK: Boot

    private func boot(active: String = "", lastGood: String = "", stale: LoadingSentinel? = nil, crashed: Bool = false,
                      trusted: Set<String> = ["a.gguf", "b.gguf", "c.gguf", "big.gguf"], bad: Set<String> = []) -> (BootDecision, [String]) {
        var marked: [String] = []
        let d = ModelBoot.decide(
            active: active, lastGood: lastGood, stale: stale, crashed: crashed, defaultFile: "a.gguf",
            resolve: { [unowned self] k in
                let f = (k as NSString).lastPathComponent
                return ModelResolution(id: f, entry: trusted.contains(f) ? ModelCatalog.bundled.defaultEntry : nil, path: disk.contains(f) ? "/models/\(f)" : nil)
            },
            isBad: { bad.contains(($0 as NSString).lastPathComponent) || marked.contains($0) },
            markBad: { marked.append($0) },
            fit: { [unowned self] r in fits[r.id] ?? .fits })
        return (d, marked)
    }

    func testBootLoadsThePersistedModelWhenDownloadedAndFitting() {
        let (d, _) = boot(active: "b.gguf")
        XCTAssertEqual(d.file, "b.gguf"); XCTAssertNil(d.notice)
        XCTAssertEqual(boot().0.file, "a.gguf", "nothing persisted: the default")
    }

    func testBootFallsBackToTheDefaultWhenMissingOrTooBig() {
        let m = boot(active: "gone.gguf").0
        XCTAssertEqual(m.file, "a.gguf"); XCTAssertNotNil(m.notice)
        let big = boot(active: "big.gguf").0
        XCTAssertEqual(big.file, "a.gguf"); XCTAssertTrue(big.notice?.contains("fits") == true)
    }

    func testStaleSentinelOnATrustedModelRetriesItNeverMarksItBad() {
        let (d, marked) = boot(active: "b.gguf", stale: LoadingSentinel(modelID: "b.gguf", staleLaunches: 5))
        XCTAssertEqual(d.file, "b.gguf")
        XCTAssertTrue(marked.isEmpty)
        XCTAssertTrue(d.notice?.contains("loading it again") == true)
    }

    func testUntrustedModelIsTriedOnceMoreThenMarkedBadAndReplacedByTheLastGoodOne() {
        let t: Set<String> = ["a.gguf", "c.gguf"]
        let first = boot(active: "b.gguf", lastGood: "c.gguf", stale: LoadingSentinel(modelID: "b.gguf", staleLaunches: 1), trusted: t)
        XCTAssertEqual(first.0.file, "b.gguf"); XCTAssertTrue(first.1.isEmpty); XCTAssertFalse(first.0.trusted)
        let second = boot(active: "b.gguf", lastGood: "c.gguf", stale: LoadingSentinel(modelID: "b.gguf", staleLaunches: 2), trusted: t)
        XCTAssertEqual(second.1, ["/models/b.gguf"])
        XCTAssertEqual(second.0.file, "c.gguf", "previous known-good model")
        XCTAssertEqual(second.0.markedBad, "b.gguf")
        let noGood = boot(active: "b.gguf", stale: LoadingSentinel(modelID: "b.gguf", staleLaunches: 2), trusted: t)
        XCTAssertEqual(noGood.0.file, "a.gguf", "no known-good: the default")
    }

    func testCrashLogWithOneStaleLaunchMarksAnUntrustedModelBadImmediately() {
        let r = boot(active: "b.gguf", stale: LoadingSentinel(modelID: "b.gguf", staleLaunches: 1), crashed: true, trusted: ["a.gguf"])
        XCTAssertEqual(r.1, ["/models/b.gguf"])
        XCTAssertEqual(r.0.file, "a.gguf")
    }

    func testAlreadyBadUntrustedModelIsSkipped() {
        let r = boot(active: "b.gguf", trusted: ["a.gguf"], bad: ["b.gguf"])
        XCTAssertEqual(r.0.file, "a.gguf"); XCTAssertEqual(r.0.markedBad, "b.gguf")
    }

    // MARK: Sentinel crash flag

    func testCrashFlagWithAStaleSentinelIsAVerdictAtOnce() {
        let d = dir.appendingPathComponent("s1")
        ModelSentinel(directory: d).begin(op: "loading", path: "/m/x.gguf")
        FileManager.default.createFile(atPath: d.appendingPathComponent("crash.flag").path, contents: Data("x".utf8))
        let s = ModelSentinel(directory: d)
        XCTAssertTrue(s.crashAtLaunch)
        XCTAssertTrue(s.isBad("/m/x.gguf"), "one stale launch plus a crash log is bad")
        XCTAssertFalse(FileManager.default.fileExists(atPath: d.appendingPathComponent("crash.flag").path), "flag consumed")
    }

    func testCrashFlagWithoutASentinelDoesNotCondemnAnything() {
        let d = dir.appendingPathComponent("s2")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: d.appendingPathComponent("crash.flag").path, contents: Data("x".utf8))
        let s = ModelSentinel(directory: d)
        XCTAssertFalse(s.crashAtLaunch)
        XCTAssertTrue((s.snapshot["bad"] as? [String])?.isEmpty == true)
    }

    func testLastGoodModelPersistsInSettings() {
        settings.lastGoodModelID = "c.gguf"
        let again = SettingsStore(fileURL: dir.appendingPathComponent("settings.json"), keychain: Keychain(service: kcService))
        XCTAssertEqual(again.lastGoodModelID, "c.gguf")
    }

    func testTemplateVerdictIsPersistedInTheModelRecord() {
        let root = dir.appendingPathComponent("m")
        let file = dir.appendingPathComponent("models.json")
        func make() -> LocalModelStore {
            LocalModelStore(files: ModelFileStore(root: root), file: file, readMeta: { _, _ in throw GGUFError.badMagic }, cachedMeta: { _ in nil }, forgetActive: { _ in })
        }
        let store = make()
        store.seedForTests(ModelRecord(id: "local/x.gguf", origin: .local, displayName: "X", relativePath: "local/x.gguf", sizeBytes: 1,
                                       params: nil, chatTemplateID: nil, ggufMeta: nil, addedAt: Date()))
        let v = TemplateVerdict(templateID: "chatml", source: "chatml", ok: false, markers: [:], mismatched: ["<start_of_turn>"])
        store.recordTemplateVerdict(fileName: "x.gguf", verdict: v)
        XCTAssertEqual(store.records.first?.templateVerdict, v)
        XCTAssertEqual((store.records.first?.json["templateVerdict"] as? [String: Any])?["ok"] as? Bool, false)
        XCTAssertEqual(make().records.first?.templateVerdict, v, "survives a relaunch")
    }

    func testSkippedLoadIsSelectedButNotLastGood() async {
        settings.lastGoodModelID = "a.gguf"
        host.skipsLoad = true; host.size = 0
        let r = await selector.select("c.gguf", force: true)
        guard case .selected = r else { return XCTFail("\(r)") }
        XCTAssertEqual(settings.activeModelID, "c.gguf", "the selection is kept")
        XCTAssertEqual(settings.lastGoodModelID, "a.gguf", "no load happened, so nothing is proven good")
    }
}
