import SwiftUI
import UIKit
import XCTest
@testable import Volocal

/// Runtime half of registry completeness (G1 #1). `scripts/scan-controls.py` parses the app source
/// and writes `control-manifest.json` (every interactive control and its `.harnessControl` id). This
/// test renders every screen that owns controls inside a real window on the device, then compares
/// the live `UIActionRegistry` against the manifest in both directions:
///  - every manifest control is actually registered (a declaration that never reaches the registry fails)
///  - every registered control is in the manifest (a control registered some other way fails)
///  - every file in the manifest is covered by a hosted screen below (a new screen with controls
///    fails until it is hosted here)
@MainActor
// target: sim (no model, audio, thermal, lock or performance dependency)
final class UIRegistryCompletenessTests: XCTestCase {
    struct Entry: Decodable { let id: String; let file: String; let control: String; let kind: String }
    struct Manifest: Decodable { let controls: [Entry] }

    private func loadManifest() throws -> Manifest {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "control-manifest", withExtension: "json"),
                                "control-manifest.json missing from the test bundle; run scripts/lint-controls.sh")
        return try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
    }

    /// Manifest ids may contain `\(expr)` interpolations; turn an id into a full-match regex.
    private func regex(for id: String) throws -> NSRegularExpression {
        var pattern = ""; var rest = Substring(id)
        while let r = rest.range(of: "\\(") {
            pattern += NSRegularExpression.escapedPattern(for: String(rest[..<r.lowerBound]))
            var depth = 1; var idx = r.upperBound
            while idx < rest.endIndex, depth > 0 {
                if rest[idx] == "(" { depth += 1 } else if rest[idx] == ")" { depth -= 1 }
                idx = rest.index(after: idx)
            }
            pattern += "[A-Za-z0-9_.\\-]+"
            rest = rest[idx...]
        }
        pattern += NSRegularExpression.escapedPattern(for: String(rest))
        return try NSRegularExpression(pattern: "^" + pattern + "$")
    }

    private func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Screens that own controls, keyed by the source file that declares them.
    private func hostedScreens() -> [(files: [String], view: AnyView)] {
        let models = UnifiedModelManager()
        let metrics = SystemMetrics()
        let pipeline = VoicePipeline()
        pipeline.metrics = metrics
        // K04: the knowledge packs over a seeded state (a catalog of three, one installed, one downloading) and the first-launch row.
        let knowledgeDir = FileManager.default.temporaryDirectory.appendingPathComponent("ui-knowledge-\(UUID().uuidString)")
        let knowledgeSettings = SettingsStore(fileURL: knowledgeDir.appendingPathComponent("settings.json"), keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        let knowledgePacks = KnowledgePacks(store: TimelineStore.knowledge(url: knowledgeDir.appendingPathComponent("knowledge.sqlite")),
                                            downloader: ModelDownloader(store: ModelFileStore(root: knowledgeDir), setIdleTimerDisabled: { _ in }, persistQueue: false),
                                            settings: knowledgeSettings, fetch: { _ in throw URLError(.notConnectedToInternet) })
        func catalogPack(_ id: String) -> CatalogPack {
            let json: [String: Any] = ["id": id, "title": id.capitalized, "articles": 10, "downloadBytes": 1_000_000, "installedBytes": 2_000_000, "sha256": String(repeating: "a", count: 64),
                                       "formatVersion": 1, "modelName": EmbedderModel.modelID, "modelVersion": EmbedderModel.sha256, "vectorSize": EmbedderModel.dims,
                                       "dataDate": "2026-12-27", "url": "https://github.com/threadedstack/volocal-knowledge/releases/download/packs-v1/\(id).vkp"]
            return try! JSONDecoder().decode(CatalogPack.self, from: JSONSerialization.data(withJSONObject: json))
        }
        knowledgePacks.seedForTests(catalog: [catalogPack("general"), catalogPack("history"), catalogPack("mathematics")],
                                    installed: [InstalledKnowledgePack(id: "history", title: "History", articles: 10, passages: 80, downloadBytes: 1, installedBytes: 2, dataDate: "2026-12-27",
                                                                       state: "ready", passageBlock: 1...80, articleBlock: 1...10)],
                                    phases: ["mathematics": .downloading(0.4)])
        let knowledgeTab = AnyView(KnowledgeSettingsView(packs: knowledgePacks, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)")))
        let keyedKeychain = Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)")
        try? BraveKey.set("ui-test-key", keychain: keyedKeychain)
        let knowledgeKeyed = AnyView(KnowledgeSettingsView(packs: knowledgePacks, keychain: keyedKeychain))
        // Without a connection: the list is the installed packs and the screen offers to read the catalog again.
        let offlinePacks = KnowledgePacks(store: TimelineStore.knowledge(url: knowledgeDir.appendingPathComponent("offline.sqlite")),
                                          downloader: ModelDownloader(store: ModelFileStore(root: knowledgeDir), setIdleTimerDisabled: { _ in }, persistQueue: false),
                                          settings: knowledgeSettings, fetch: { _ in throw URLError(.notConnectedToInternet) })
        offlinePacks.seedForTests(catalog: [], installed: [InstalledKnowledgePack(id: "history", title: "History", articles: 10, passages: 80, downloadBytes: 1, installedBytes: 2,
                                                                                  dataDate: "2026-12-27", state: "ready", passageBlock: 1...80, articleBlock: 1...10)],
                                  state: .failed("offline"))
        let knowledgeOffline = AnyView(KnowledgeSettingsView(packs: offlinePacks, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)")))
        let onboarding = AnyView(OnboardingView(settings: knowledgeSettings, packs: knowledgePacks).environmentObject(models))
        // The retry control only exists for a failed model: render one card per model type in the error state.
        let cards = AnyView(VStack {
            ForEach(ModelRegistry.ModelType.allCases) { type in
                ModelStatusCard(type: type, state: .error("forced"), onRetry: {})
            }
        })
        // D06: the drawer's model row shows Retry only after a failed activation; the loading screen only with a boot error.
        ModelSelector.shared.seedFailureForTests(ModelFailure(id: "x.gguf", reason: "forced"))
        let failedPipeline = VoicePipeline()
        failedPipeline.currentError = "LLM failed to load: forced"
        let loading = AnyView(ModelLoadingView().environmentObject(failedPipeline))
        // F06: the face's tap target, with the drawer open (mic, toggles, Settings).
        FaceHomeState.shared.drawerVisible = true
        let face = AnyView(FaceHomeView(holder: FaceController.shared).environmentObject(metrics).environmentObject(pipeline))
        // S03: list (rows of a temp store with a user persona) and both editor variants (built-in: reset; user: delete).
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ui-personas-\(UUID().uuidString).json")
        let store = PersonaStore(fileURL: tmp)
        let user = Persona(name: "UI test", systemPrompt: "You are a test.")
        store.seedForTests(user)
        let list = AnyView(PersonaListView(store: store))
        let editBuiltIn = AnyView(NavigationStack { PersonaEditorView(personaID: Persona.defaultID, store: store) })
        let editUser = AnyView(NavigationStack { PersonaEditorView(personaID: user.id, store: store) })
        // S02: the Brain tab's three pages over a temp store (one record, one running and one paused download, HF rows).
        let brainMain = AnyView(BrainSettingsView(model: brainModel(.main)))
        let brainModels = AnyView(BrainSettingsView(model: brainModel(.models)))
        let hfResults = brainModel(.hf)
        hfResults.setHFForTests(results: [HFModelSummary(id: "ui/test-GGUF", author: "ui", downloads: 10, likes: 1, gated: false, lastModified: nil, tags: [], gguf: nil)],
                                repo: nil, files: [], next: URL(string: "https://huggingface.co/api/models?cursor=x"))
        let hfFiles = brainModel(.hf)
        hfFiles.setHFForTests(results: [], repo: "ui/test-GGUF", files: [HFFile(path: "ui-Q4_K_M.gguf", size: 1_000_000, sha256: String(repeating: "a", count: 64))])
        // S01: the settings drawer shell (done, tab strip) on the Persona tab, which also hosts the embedded persona list.
        SettingsSheetState.shared.tab = .persona
        let settingsView = AnyView(SettingsRootView())
        // S04: the Remote tab's own screen (the key field, test, fetch, timeout, server type, model rows).
        let remoteView = AnyView(RemoteSettingsView(model: remoteModelWithRows()))
        // S05: the Voice tab with every voice on disk (select/preview) and with none (download).
        let withVoices = VoiceController()
        withVoices.onDiskProvider = { TTSManager.voiceNames }
        withVoices.refresh()
        let noVoices = VoiceController()
        noVoices.onDiskProvider = { [] }
        noVoices.refresh()
        let voiceOn = AnyView(VoiceSettingsView(voices: withVoices))
        let voiceOff = AnyView(VoiceSettingsView(voices: noVoices))
        // S06: the Face tab (accent presets + hex, gallery link, idle toggles, sleep choices, overlays).
        let faceTab = AnyView(FaceSettingsView())
        // R01a: the Rules list (rows of a temp store) and both editors (new: Save; saved: Save and Delete).
        let ruleStore = RuleStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("ui-rules-\(UUID().uuidString)/rules.json"))
        let rule = try! ruleStore.add(text: "UI test rule")
        let ruleList = AnyView(RuleListView(store: ruleStore))
        let ruleNew = AnyView(NavigationStack { RuleEditorView(ruleID: nil, store: ruleStore) })
        let ruleSaved = AnyView(NavigationStack { RuleEditorView(ruleID: rule.id, store: ruleStore) })
        // V03: the Camera tab, continuous with the permission not asked yet (interval, Allow) and denied (Open iOS Settings).
        let cameraTab = AnyView(cameraSettings(permission: .notDetermined, mode: .continuous))
        let cameraDenied = AnyView(cameraSettings(permission: .denied, mode: .onRequest, download: true))
        // T01: the Memory tab over an empty temp timeline (Erase memory) and with the confirmation showing.
        let memoryRecorder = TimelineRecorder(store: TimelineStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("ui-timeline-\(UUID().uuidString)/timeline.sqlite")))
        let memoryTab = AnyView(MemorySettingsView(timeline: memoryRecorder))
        let memoryConfirm = AnyView(MemorySettingsView(timeline: memoryRecorder, confirming: true))
        // F07: the mood gallery (Play all, Done, intensity, one tile per mood).
        let gallery = AnyView(MoodGalleryView())
        // V04d: a tool that declares a limit, changed from its own value (the field and Reset).
        ToolLimits.shared.declare("limit_test", 5); ToolLimits.shared.set("limit_test", seconds: 8)
        let toolLimits = AnyView(List { ToolLimitsSection() })
        return [(["Volocal/Models/OnboardingView.swift"], onboarding),
                (["Volocal/Settings/ToolLimitsSection.swift"], toolLimits),
                (["Volocal/Settings/MoodGalleryView.swift"], gallery),
                (["Volocal/Settings/FaceSettingsView.swift"], faceTab),
                (["Volocal/Settings/CameraSettingsView.swift"], cameraTab),
                (["Volocal/Settings/CameraSettingsView.swift"], cameraDenied),
                (["Volocal/Settings/MemorySettingsView.swift"], memoryTab),
                (["Volocal/Settings/MemorySettingsView.swift"], memoryConfirm),
                (["Volocal/Settings/KnowledgeSettingsView.swift"], knowledgeTab),
                (["Volocal/Settings/KnowledgeSettingsView.swift"], knowledgeKeyed),
                (["Volocal/Settings/KnowledgeSettingsView.swift"], knowledgeOffline),
                (["Volocal/Settings/RemoteSettingsView.swift"], remoteView),
                (["Volocal/Settings/VoiceSettingsView.swift"], voiceOn),
                (["Volocal/Settings/VoiceSettingsView.swift"], voiceOff),
                (["Volocal/Settings/SettingsRootView.swift"], settingsView),
                (["Volocal/Settings/BrainSettingsView.swift", "Volocal/Settings/SamplingSettingsView.swift", "Volocal/Settings/TemplatePickerView.swift"], brainMain),
                (["Volocal/Settings/BrainSettingsView.swift", "Volocal/Settings/ModelListView.swift"], brainModels),
                (["Volocal/Settings/HFSearchView.swift"], AnyView(HFSearchView(model: hfResults))),
                (["Volocal/Settings/HFSearchView.swift"], AnyView(HFSearchView(model: hfFiles))),
                (["Volocal/Settings/RuleListView.swift"], ruleList),
                (["Volocal/Settings/RuleEditorView.swift"], ruleNew),
                (["Volocal/Settings/RuleEditorView.swift"], ruleSaved),
                (["Volocal/Settings/PersonaListView.swift"], list),
                (["Volocal/Settings/PersonaEditorView.swift"], editBuiltIn),
                (["Volocal/Settings/PersonaEditorView.swift"], editUser),
                (["Volocal/Models/OnboardingView.swift"], cards),
                (["Volocal/App/ModelLoadingView.swift"], loading),
                (["Volocal/App/FaceHomeView.swift", "Volocal/App/DrawerOverlay.swift"], face)]
    }

    private func brainModel(_ page: BrainPage) -> BrainSettingsModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-brain-\(UUID().uuidString)")
        let files = ModelFileStore(root: root)
        let store = LocalModelStore(files: files, file: root.appendingPathComponent("m.json"),
                                    readMeta: { _, _ in throw GGUFError.badMagic }, cachedMeta: { _ in nil }, forgetActive: { _ in })
        store.seedForTests(ModelRecord(id: "local/ui.gguf", origin: .local, displayName: "UI", relativePath: "local/ui.gguf", sizeBytes: 1,
                                       params: nil, chatTemplateID: nil, ggufMeta: nil, addedAt: Date()))
        let settings = SettingsStore(fileURL: root.appendingPathComponent("settings.json"), keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        let downloader = ModelDownloader(store: files, setIdleTimerDisabled: { _ in }, persistQueue: false)
        let m = BrainSettingsModel(settings: settings, store: store, downloader: downloader, llm: { nil })
        var running = DownloadItem(spec: DownloadSpec(repo: "ui/run", file: "run.gguf", size: 100, sha256: String(repeating: "b", count: 64), url: nil))
        running.state = .downloading; running.bytes = 40; running.total = 100
        var paused = DownloadItem(spec: DownloadSpec(repo: "ui/stop", file: "stop.gguf", size: 100, sha256: String(repeating: "c", count: 64), url: nil))
        paused.state = .cancelled; paused.bytes = 30; paused.total = 100
        m.testDownloads = [running, paused]
        m.page = page
        return m
    }

    private func cameraSettings(permission: CameraPermission, mode: CameraMode, download: Bool = false) -> CameraSettingsView {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-camera-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let settings = SettingsStore(fileURL: root.appendingPathComponent("settings.json"), keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        settings.camera.mode = mode
        let camera = CameraService(settings: settings, observeSystem: false)
        camera.seedPermissionForTests(permission)
        if download { camera.visionDownload = { {} } }   // the projector is missing: the Download action shows
        return CameraSettingsView(store: settings, camera: camera)
    }

    private func remoteModelWithRows() -> RemoteSettingsModel {
        let m = RemoteSettingsModel()
        m.setModelsForTests([RemoteModelInfo(id: "ui-test-model")])
        return m
    }

    private func window() throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
                                  "no window scene in the test host")
        let w = UIWindow(windowScene: scene)
        // Lists instantiate only the rows inside the window, so the window is tall enough for every row of any screen: which controls
        // register must not depend on the device's screen height, its orientation or how long a list above them is.
        w.frame = CGRect(x: 0, y: 0, width: min(scene.coordinateSpace.bounds.width, scene.coordinateSpace.bounds.height), height: 4000)
        w.windowLevel = .alert
        return w
    }

    private func settle(_ seconds: TimeInterval = 1.0) async {
        try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
    }

    func testManifestIsNonTrivialAndWellFormed() throws {
        let m = try loadManifest()
        XCTAssertGreaterThanOrEqual(m.controls.count, 4)
        XCTAssertEqual(Set(m.controls.map(\.id)).count, m.controls.count, "duplicate ids in manifest")
        for c in m.controls { XCTAssertFalse(c.id.isEmpty); XCTAssertTrue(["action", "text"].contains(c.kind)) }
    }

    func testRegistryMatchesManifestBothWays() async throws {
        let manifest = try loadManifest()
        let reg = UIActionRegistry.shared
        for id in reg.entries.keys { reg.unregister(id: id) }

        let screens = hostedScreens()
        let covered = Set(screens.flatMap(\.files))
        let declaredFiles = Set(manifest.controls.map(\.file))
        XCTAssertEqual(declaredFiles.subtracting(covered), [], "screens with controls that this test does not host")
        XCTAssertEqual(covered.subtracting(declaredFiles), [], "hosted screens with no manifest controls (stale host list)")

        var registered: [String: UIActionRegistry.Entry] = [:]
        for screen in screens {
            let w = try window()
            let host = UIHostingController(rootView: screen.view)
            w.rootViewController = host
            w.makeKeyAndVisible()
            await settle()
            for (id, e) in reg.entries { registered[id] = e }
            w.isHidden = true
            w.rootViewController = nil
            await settle(0.3)
        }
        for id in reg.entries.keys { reg.unregister(id: id) }

        let regexes = try manifest.controls.map { ($0, try regex(for: $0.id)) }
        // An id declared literally (`brain.sampling.reset`) also matches a sibling pattern (`brain.sampling.\(key)`): it belongs to the literal.
        let literals = Set(manifest.controls.map(\.id).filter { !$0.contains("\\(") })
        for (c, re) in regexes {
            let hits = registered.filter { matches(re, $0.key) && (!c.id.contains("\\(") || !literals.contains($0.key)) }
            XCTAssertFalse(hits.isEmpty, "manifest control '\(c.id)' (\(c.file)) never registered; registered=\(registered.keys.sorted())")
            for (id, e) in hits { XCTAssertEqual(e.kind, c.kind, "kind mismatch for \(id)") }
        }
        for id in registered.keys.sorted() {
            XCTAssertTrue(regexes.contains { matches($0.1, id) }, "registered control '\(id)' is not in the manifest")
        }
        // Every model type produced its own retry control (the interpolated id is really per-type).
        for t in ModelRegistry.ModelType.allCases {
            XCTAssertNotNil(registered["onboarding.retry.\(t.rawValue)"], "retry control for \(t.rawValue)")
        }
        print("REGISTRY-COMPLETENESS registered=\(registered.keys.sorted()) manifest=\(manifest.controls.map(\.id))")
    }
}
