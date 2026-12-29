import SwiftUI
import UIKit
import XCTest
@testable import Volocal

// target: sim (the Knowledge tab's screen over seeded state: no model, audio or performance dependency)

/// The Knowledge tab as it is drawn: hosted in a window, driven through the same registry the harness uses (`ui_action`, `ui_set_text`).
@MainActor
final class KnowledgeSettingsTests: XCTestCase {
    private func pack(_ id: String, _ title: String, articles: Int = 100, download: Int64 = 465_526_784, installed: Int64 = 561_512_448) -> CatalogPack {
        let json: [String: Any] = ["id": id, "title": title, "articles": articles, "downloadBytes": download, "installedBytes": installed,
                                   "sha256": String(repeating: "a", count: 64), "formatVersion": 1, "modelName": EmbedderModel.modelID,
                                   "modelVersion": EmbedderModel.sha256, "vectorSize": EmbedderModel.dims, "dataDate": "2026-12-27",
                                   "url": "https://github.com/threadedstack/volocal-knowledge/releases/download/packs-v1/\(id).vkp"]
        return try! JSONDecoder().decode(CatalogPack.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func installedRow(_ id: String, _ title: String) -> InstalledKnowledgePack {
        InstalledKnowledgePack(id: id, title: title, articles: 100, passages: 800, downloadBytes: 1_000, installedBytes: 2_000, dataDate: "2026-12-27", state: "ready",
                               passageBlock: 1...800, articleBlock: 1...100)
    }

    private func seededPacks(busy: Bool = false) -> KnowledgePacks {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ui-knowledge-\(UUID().uuidString)")
        let packs = KnowledgePacks(store: TimelineStore.knowledge(url: dir.appendingPathComponent("knowledge.sqlite")),
                                   downloader: ModelDownloader(store: ModelFileStore(root: dir), setIdleTimerDisabled: { _ in }, persistQueue: false),
                                   settings: SettingsStore(fileURL: dir.appendingPathComponent("settings.json"),
                                                           keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)")),
                                   fetch: { _ in throw URLError(.notConnectedToInternet) })
        packs.seedForTests(catalog: [pack("general", "General"), pack("mathematics", "Mathematics"), pack("history", "History")],
                           installed: [installedRow("history", "History")],
                           phases: busy ? ["mathematics": .downloading(0.4)] : [:])
        return packs
    }

    private func window() throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first, "no window scene in the test host")
        let w = UIWindow(windowScene: scene)
        w.frame = CGRect(x: 0, y: 0, width: min(scene.coordinateSpace.bounds.width, scene.coordinateSpace.bounds.height), height: 4000)
        w.windowLevel = .alert
        return w
    }

    private func host<V: View>(_ view: V, _ body: () async throws -> Void) async throws {
        let reg = UIActionRegistry.shared
        for id in reg.entries.keys { reg.unregister(id: id) }
        let w = try window()
        w.rootViewController = UIHostingController(rootView: view)
        w.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(600))
        defer { w.isHidden = true; w.rootViewController = nil; for id in reg.entries.keys { reg.unregister(id: id) } }
        try await body()
    }

    func testTheScreenHasTheKeyFieldTheFilterAndOneControlPerPackState() async throws {
        let packs = seededPacks(busy: true)
        let keychain = Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)")
        try await host(KnowledgeSettingsView(packs: packs, keychain: keychain)) {
            let ids = Set(UIActionRegistry.shared.entries.keys)
            for id in ["knowledge.brave.key", "knowledge.brave.save", "knowledge.filter", "knowledge.pack.download.general", "knowledge.pack.cancel.mathematics",
                       "knowledge.pack.remove.history"] {
                XCTAssertTrue(ids.contains(id), "\(id) missing; on screen: \(ids.sorted())")
            }
            XCTAssertFalse(ids.contains("knowledge.pack.download.history"), "an installed pack has Remove, not Download")
            XCTAssertFalse(ids.contains("knowledge.pack.remove.general"))
        }
    }

    func testTypingInTheFilterNarrowsTheListOnScreen() async throws {
        let packs = seededPacks()
        try await host(KnowledgeSettingsView(packs: packs, keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))) {
            let reg = UIActionRegistry.shared
            @MainActor func packControls() -> [String] { reg.entries.keys.filter { $0.hasPrefix("knowledge.pack.") }.sorted() }
            XCTAssertEqual(packControls(), ["knowledge.pack.download.general", "knowledge.pack.download.mathematics", "knowledge.pack.remove.history"])
            try reg.setText(id: "knowledge.filter", text: "math")
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(packControls(), ["knowledge.pack.download.mathematics"])
            try reg.setText(id: "knowledge.filter", text: "")
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(packControls().count, 3)
        }
    }

    func testTheBraveKeyIsSavedToTheKeychainShownMaskedAndRemoved() async throws {
        let keychain = Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)")
        defer { try? keychain.delete(account: BraveKey.account) }
        try await host(KnowledgeSettingsView(packs: seededPacks(), keychain: keychain)) {
            let reg = UIActionRegistry.shared
            XCTAssertNil(BraveKey.get(keychain: keychain))
            try reg.setText(id: "knowledge.brave.key", text: "  BSA-test-key  ")
            try await Task.sleep(for: .milliseconds(300))
            try reg.perform(id: "knowledge.brave.save")
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(BraveKey.get(keychain: keychain), "BSA-test-key")
            XCTAssertNotNil(reg.entries["knowledge.brave.remove"], "with a key the screen offers Remove")
            XCTAssertNil(reg.entries["knowledge.brave.key"], "and no longer shows the key")
            try reg.perform(id: "knowledge.brave.remove")
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertNil(BraveKey.get(keychain: keychain))
            XCTAssertNotNil(reg.entries["knowledge.brave.key"])
        }
    }

    func testCreditsNameWikipediaTheLicenceTheChangesTheDataDateAndLinkEachPacksArticleList() {
        let c = KnowledgeCopy.credit
        XCTAssertTrue(c.contains("Wikipedia"))
        XCTAssertTrue(c.contains("CC BY-SA 4.0"))
        XCTAssertTrue(c.contains("split into passages"))
        XCTAssertEqual(KnowledgeCopy.licenceURL.absoluteString, "https://creativecommons.org/licenses/by-sa/4.0/")
        let rows = seededPacks().rows
        XCTAssertEqual(KnowledgeCopy.dataDates(rows), "2026-12-27")
        XCTAssertEqual(KnowledgePacks.articleListURL("mathematics").absoluteString, "https://github.com/threadedstack/volocal-knowledge/blob/main/articles/mathematics.txt")
    }

    func testTheFirstLaunchScreenHasTheGeneralRowWithItsSwitchStartingOn() async throws {
        let packs = seededPacks()
        let settings = SettingsStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("ui-offer-\(UUID().uuidString).json"),
                                     keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        XCTAssertEqual(settings.knowledgeOffer, .notShown)
        try await host(KnowledgeOfferRow(settings: settings, packs: packs)) {
            XCTAssertEqual(settings.knowledgeOffer, .on, "showing the screen starts the switch on")
            XCTAssertNotNil(UIActionRegistry.shared.entries["onboarding.knowledge"])
            try UIActionRegistry.shared.perform(id: "onboarding.knowledge")
            XCTAssertEqual(settings.knowledgeOffer, .off)
            try UIActionRegistry.shared.perform(id: "onboarding.knowledge")
            XCTAssertEqual(settings.knowledgeOffer, .on)
        }
    }

    private func onboarding(ready: Bool) -> (UnifiedModelManager, SettingsStore, OnboardingView) {
        let m = UnifiedModelManager()
        for t in ModelRegistry.ModelType.allCases { m.modelStates[t] = ready ? .downloaded : .notDownloaded }
        let settings = SettingsStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("ui-offer-\(UUID().uuidString).json"),
                                     keychain: Keychain(service: "com.threadedstack.volocal.tests.\(UUID().uuidString)"))
        return (m, settings, OnboardingView(settings: settings, packs: seededPacks()))
    }

    func testTheOfferRowStaysForTheWholeFirstLaunchWhileModelsArrive() async throws {
        let (m, settings, view) = onboarding(ready: false)
        try await host(view.environmentObject(m)) {
            XCTAssertNotNil(UIActionRegistry.shared.entries["onboarding.knowledge"])
            XCTAssertEqual(settings.knowledgeOffer, .on)
            m.modelStates[.llm] = .downloaded
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertNotNil(UIActionRegistry.shared.entries["onboarding.knowledge"], "a model arriving does not take the switch away")
        }
    }

    func testAnAppThatAlreadyHadItsModelsIsNotShownTheOfferRow() async throws {
        let (m, settings, view) = onboarding(ready: true)
        m.modelStates[.search] = .notDownloaded   // the search model became required: the screen shows for it
        try await host(view.environmentObject(m)) {
            XCTAssertNil(UIActionRegistry.shared.entries["onboarding.knowledge"])
            XCTAssertEqual(settings.knowledgeOffer, .notShown)
        }
    }
}
