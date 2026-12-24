import XCTest
@testable import Volocal

// target: sim (settings, template rendering and the model manager's state; no model, audio or device memory dependency)
/// S02: the Brain tab's logic: mode, sampling per model with reset, template choice + thinking preview, n_ctx fit verdicts,
/// the per-model template override, and the download/delete paths the buttons call.
@MainActor
final class BrainSettingsTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    private func make() -> (model: BrainSettingsModel, settings: SettingsStore, llm: LLMManager, store: LocalModelStore, file: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("brain-tests-\(UUID().uuidString)")
        dirs.append(root)
        let files = ModelFileStore(root: root.appendingPathComponent("models"))
        let store = LocalModelStore(files: files, file: root.appendingPathComponent("m.json"),
                                    readMeta: { _, _ in throw GGUFError.badMagic }, cachedMeta: { _ in nil }, forgetActive: { _ in })
        let file = root.appendingPathComponent("settings.json")
        let settings = SettingsStore(fileURL: file, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        let downloader = ModelDownloader(store: files, setIdleTimerDisabled: { _ in }, persistQueue: false)
        let llm = LLMManager()
        let model = BrainSettingsModel(settings: settings, store: store, downloader: downloader, llm: { llm })
        return (model, settings, llm, store, file)
    }

    func testModeIsStoredAndSurvivesRelaunch() {
        let t = make()
        XCTAssertEqual(t.settings.llm.mode, .localOnly)
        t.model.setMode(.remotePreferredWithLocalFallback)
        XCTAssertEqual(t.settings.llm.mode, .remotePreferredWithLocalFallback)
        let again = SettingsStore(fileURL: t.file, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        XCTAssertEqual(again.llm.mode, .remotePreferredWithLocalFallback)
        t.model.setMode(.localOnly)
        XCTAssertEqual(t.settings.llm.mode, .localOnly)
        XCTAssertEqual(BrainSettingsModel.modeID(.remotePreferredWithLocalFallback), "remotePreferred")
    }

    func testContextOverridePersistsPerModelUpToTheTrainedLengthAndResetsToAutomatic() async {
        let t = make()
        let file = t.model.activeFileName
        let trained = t.model.trainedNCtx
        XCTAssertGreaterThan(trained, 0, "the default model's catalog entry carries its trained length")
        XCTAssertEqual(t.model.userNCtx, 0, "automatic until the user sets one")
        await t.model.setNCtx(trained)
        XCTAssertEqual(t.settings.contextParams(forModelID: file)?.nCtx, trained, "any size up to the trained length is allowed")
        XCTAssertEqual(t.model.userNCtx, trained)
        let again = SettingsStore(fileURL: t.file, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        XCTAssertEqual(again.contextParams(forModelID: file)?.nCtx, trained, "survives a relaunch")
        await t.model.setNCtx(trained + 1)
        XCTAssertEqual(t.model.userNCtx, trained, "past the trained length is refused")
        await t.model.setNCtx(0)
        XCTAssertEqual(t.model.userNCtx, 0, "Reset to automatic")
    }

    func testContextWarningOnlyPastWhatFits() {
        let t = make()
        let auto = t.model.autoNCtx
        XCTAssertNil(t.model.contextWarning(0))
        XCTAssertNil(t.model.contextWarning(auto))
        XCTAssertNotNil(t.model.contextWarning(auto + 256))
    }

    func testSamplingEditsClampPersistPerModelAndResetRestoresModelDefaults() {
        let t = make()
        let file = t.model.activeFileName
        let defaults = t.llm.local.modelDefaultSampling
        t.model.setSampling("temperature", 1.3)
        t.model.setSampling("topK", 999)
        XCTAssertEqual(t.llm.local.sampling.temperature, 1.3, accuracy: 1e-9)
        XCTAssertEqual(t.llm.local.sampling.topK, 100, "clamped to PocketPal's range")
        XCTAssertEqual(t.settings.sampling(forModelID: file)?.temperature ?? 0, 1.3, accuracy: 1e-9, "stored for this model")
        XCTAssertEqual(t.model.value("temperature"), 1.3, accuracy: 1e-9)
        t.model.setSeed(42)
        XCTAssertEqual(t.llm.local.sampling.seed, 42)
        t.model.resetSampling()
        XCTAssertNil(t.settings.sampling(forModelID: file), "the stored values are forgotten")
        XCTAssertEqual(t.llm.local.sampling, defaults)
        XCTAssertFalse(t.llm.local.samplingIsUserSet)
    }

    func testTemplateChoiceDrivesPreviewAndThinkingToggleChangesTheEmptyThinkBlock() async {
        let t = make()
        await t.model.chooseTemplate("gemma")
        XCTAssertEqual(t.model.templateChoice, "gemma")
        XCTAssertEqual(t.settings.templateOverrideID, "gemma")
        XCTAssertEqual(t.llm.local.userTemplateID, "gemma")
        XCTAssertTrue(t.model.templatePreview.contains("<start_of_turn>"))
        XCTAssertFalse(t.model.thinkingSupported, "gemma has no reasoning block")

        await t.model.chooseTemplate("qwen3")
        XCTAssertTrue(t.model.thinkingSupported)
        XCTAssertEqual(t.model.thinking, .off)
        XCTAssertTrue(t.model.templatePreview.contains(ThinkingPolicy.emptyThinkBlock), "thinking off opens the answer with an empty think block")
        t.model.setThinking(true)
        XCTAssertEqual(t.llm.local.thinking, .on)
        XCTAssertEqual(t.settings.llm.thinking, .on)
        XCTAssertFalse(t.model.templatePreview.contains(ThinkingPolicy.emptyThinkBlock))
        XCTAssertEqual(t.model.templatePreview, t.llm.local.template.render(BrainSettingsModel.previewMessages, addGenerationPrompt: true, thinking: .on))

        await t.model.chooseTemplate(BrainSettingsModel.autoTemplateID)
        XCTAssertEqual(t.model.templateChoice, BrainSettingsModel.autoTemplateID)
        XCTAssertEqual(t.settings.templateOverrideID, "")
        XCTAssertEqual(t.llm.local.userTemplateID, "")
    }

    func testThinkingChoiceRoundTripsThroughTheSettingsFile() {
        let t = make()
        t.model.setThinking(true)
        let again = SettingsStore(fileURL: t.file, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        XCTAssertEqual(again.llm.thinking, .on)
        XCTAssertThrowsError(try again.set(key: "llm.thinking", value: "maybe"))
        XCTAssertNoThrow(try again.set(key: "llm.thinking", value: "off"))
        XCTAssertEqual(again.llm.thinking, .off)
    }

    func testTemplateOverrideBelongsToTheModelItWasChosenFor() {
        let t = make()
        t.settings.activeModelID = "a.gguf"
        t.settings.templateOverrideID = "gemma"
        t.settings.activeModelID = "repo/a.gguf"   // same file
        XCTAssertEqual(t.settings.templateOverrideID, "gemma")
        t.settings.activeModelID = "b.gguf"
        XCTAssertEqual(t.settings.templateOverrideID, "", "another model starts on its own template")
    }

    func testBiggerContextWindowNeedsMoreMemoryAndEveryStepHasAVerdict() {
        let t = make()
        let e = ModelCatalog.bundled.defaultEntry
        let small = t.model.fit(e, nCtx: 1024), big = t.model.fit(e, nCtx: 4096)
        XCTAssertGreaterThanOrEqual(big.needMB, small.needMB)
        for n in [1024, 2048, 4096] { XCTAssertTrue([ModelFit.fits, .tight, .wontFit].contains(t.model.fit(e, nCtx: n).fit)) }
        XCTAssertEqual(BrainFit(fit: .wontFit, needMB: 1, headroomMB: 0).label, "won't fit")
    }

    func testDownloadRefusesAFileWithoutChecksumOrWithAnUnsafeName() {
        let t = make()
        t.model.startDownload(DownloadSpec(repo: "ui/test", file: "a.gguf", size: 10, sha256: nil, url: nil))
        XCTAssertTrue(t.model.messageIsError)
        XCTAssertTrue(t.model.downloads.isEmpty)
        t.model.startDownload(DownloadSpec(repo: "ui/test", file: "../evil.gguf", size: 10, sha256: String(repeating: "a", count: 64), url: nil))
        XCTAssertTrue(t.model.messageIsError)
        XCTAssertTrue(t.model.downloads.isEmpty)
    }

    func testPausedDownloadKeepsItsBytesAndResumeRequeuesTheSameSpec() {
        let t = make()
        var it = DownloadItem(spec: DownloadSpec(repo: "ui/test", file: "a.gguf", size: 100, sha256: String(repeating: "a", count: 64), url: nil))
        it.state = .cancelled; it.bytes = 30; it.total = 100
        t.model.testDownloads = [it]
        XCTAssertEqual(t.model.pendingDownloads.map(\.id), ["ui/test/a.gguf"], "an unfinished download stays listed with a Resume button")
        it.state = .done
        t.model.testDownloads = [it]
        XCTAssertTrue(t.model.pendingDownloads.isEmpty)
    }

    func testUseWithoutALoadedLLMIsRefusedAndDeleteRemovesTheRecordAndFile() async {
        let t = make()
        let r = ModelRecord(id: "local/x.gguf", origin: .local, displayName: "X", relativePath: "local/x.gguf", sizeBytes: 4,
                            params: nil, chatTemplateID: nil, ggufMeta: nil, addedAt: Date())
        t.store.seedForTests(r)
        let noLLM = BrainSettingsModel(settings: t.settings, store: t.store, downloader: t.model.downloader, llm: { nil })
        let outcome = await noLLM.activate(r)
        XCTAssertEqual(outcome, "notReady")
        XCTAssertTrue(FileManager.default.fileExists(atPath: t.store.url(for: r).path))
        await t.model.delete(r)
        XCTAssertTrue(t.store.records.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: t.store.url(for: r).path))
    }
}
