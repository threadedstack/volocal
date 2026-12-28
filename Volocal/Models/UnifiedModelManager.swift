import Foundation
import FluidAudio
import Combine
import os

private let logger = VLog.logger("models")

/// Unified model manager tracking download state for all 4 required models (LLM, STT, TTS, search).
/// Downloads LLM and the search model from HuggingFace, STT and TTS via FluidAudio with progress.
@MainActor
final class UnifiedModelManager: ObservableObject {
    @Published var modelStates: [ModelRegistry.ModelType: ModelState] = [:]
    @Published var error: String?

    enum ModelState: Equatable {
        case notDownloaded
        case downloading(progress: Double)
        case downloaded
        case error(String)

        var isReady: Bool {
            if case .downloaded = self { return true }
            return false
        }

        var progress: Double {
            if case .downloading(let p) = self { return p }
            if case .downloaded = self { return 1.0 }
            return 0
        }
    }

    var allModelsReady: Bool {
        ModelRegistry.ModelType.allCases.allSatisfy { modelStates[$0]?.isReady == true }
    }

    /// Which models are not on this device, and what that means right now (nil when all are present). Offline it says
    /// so plainly: nothing is attempted, the models have to be downloaded once with a connection.
    var missingNotice: String? {
        let missing = ModelRegistry.ModelType.allCases.filter { modelStates[$0]?.isReady != true }
        guard !missing.isEmpty else { return nil }
        let names = missing.map(\.displayName).joined(separator: ", ")
        return NetworkGate.shared.isOffline
            ? "Missing on this device: \(names). You are offline, so nothing was downloaded. Connect to the internet and download them."
            : "Missing on this device: \(names)."
    }

    private var offerBag: AnyCancellable?

    var llmModelPath: String? {
        ModelRegistry.llmModelPath
    }

    init() {
        let d = ModelCatalog.bundled.defaultEntry
        ModelFileStore.shared.migrateLegacy(repo: d.hfRepo, file: d.hfFilename)
        // Its projector too: a flat copy is moved under hf/<author>/<repo>/ like the model, never left flat (D03).
        if let p = d.mmproj { ModelFileStore.shared.migrateLegacy(repo: p.hfRepo, file: p.hfFilename) }
        ModelRegistry.migrateLegacyTTS()
        checkExistingModels()
        // D04: a delete or import changes what is on disk (deleting the default returns the LLM card to "not downloaded").
        NotificationCenter.default.addObserver(forName: .modelFilesChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkExistingModels() }
        }
        // The knowledge file is opened at launch, which also finishes an install or removal a kill cut off (K02's `KnowledgeLive.open`).
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, !ProcessInfo.processInfo.arguments.contains("-VolocalTestHost") {
            Task { try? await KnowledgeLive.open() }
        }
        // Knowledge packs (section 4 of the knowledge plan): once the required models are on the phone, a pack file a kill left behind is installed and the
        // first-launch offer of General starts, in the background. Hosted unit tests never start it.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil, !ProcessInfo.processInfo.arguments.contains("-VolocalTestHost") {
            offerBag = $modelStates
                .map { states in ModelRegistry.ModelType.allCases.allSatisfy { states[$0]?.isReady == true } }
                .removeDuplicates()
                .filter { $0 }
                .sink { _ in Task { await KnowledgePacks.shared.runFirstLaunchOffer() } }
        }
    }

    private func checkExistingModels() {
        // LLM: check if GGUF file exists
        if ModelRegistry.llmModelPath != nil {
            modelStates[.llm] = .downloaded
        } else {
            modelStates[.llm] = .notDownloaded
        }

        // STT / TTS: every required file must be present (X01), not one sentinel.
        modelStates[.stt] = ModelRegistry.sttComplete() ? .downloaded : .notDownloaded
        modelStates[.tts] = ModelRegistry.ttsComplete() ? .downloaded : .notDownloaded

        // Search: the model file, complete.
        EmbedderModel.shared.refresh()
        modelStates[.search] = EmbedderModel.shared.state == .ready ? .downloaded : .notDownloaded
    }

    // MARK: - Download

    func downloadAllModels() async {
        guard gateDownloads() else { return }
        await withTaskGroup(of: Void.self) { group in
            if modelStates[.llm]?.isReady != true {
                group.addTask { await self.downloadLLM() }
            }
            if modelStates[.stt]?.isReady != true {
                group.addTask { await self.downloadSTT() }
            }
            if modelStates[.tts]?.isReady != true {
                group.addTask { await self.downloadTTS() }
            }
            if modelStates[.search]?.isReady != true {
                group.addTask { await self.downloadSearch() }
            }
        }
    }

    /// Every download starts here: offline it ends with a clear message and no request at all.
    private func gateDownloads() -> Bool {
        do { try NetworkGate.allow(.download); return true } catch {
            let missing = ModelRegistry.ModelType.allCases.filter { modelStates[$0]?.isReady != true }
            for t in missing { modelStates[t] = .error(error.localizedDescription) }
            self.error = "Cannot download \(missing.map(\.displayName).joined(separator: ", ")): \(error.localizedDescription)"
            logger.error("[models] download refused: \(error.localizedDescription)")
            return false
        }
    }

    func retryModel(_ type: ModelRegistry.ModelType) async {
        modelStates[type] = .notDownloaded
        error = nil
        guard gateDownloads() else { return }

        switch type {
        case .llm: await downloadLLM()
        case .stt: await downloadSTT()
        case .tts: await downloadTTS()
        case .search: await downloadSearch()
        }
    }

    // MARK: - LLM Download (D03 ModelDownloader: resume, sha256, preflight)

    private func downloadLLM() async {
        modelStates[.llm] = .downloading(progress: 0)
        let downloader = ModelDownloader.shared
        let spec: DownloadSpec
        do { spec = try await ModelDownloader.spec(catalogKey: ModelCatalog.bundled.defaultEntry.id) } catch {
            modelStates[.llm] = .error("\(error)")
            self.error = "LLM download failed: \(error)"
            return
        }
        let bag = downloader.$downloads.sink { [weak self] items in
            guard let it = items.first(where: { $0.id == spec.id }), case .downloading = self?.modelStates[.llm] ?? .notDownloaded else { return }
            self?.modelStates[.llm] = .downloading(progress: it.progress)
        }
        defer { bag.cancel() }
        downloader.enqueue(spec)
        let result = await downloader.wait(id: spec.id)
        switch result?.state {
        case .done:
            modelStates[.llm] = .downloaded
            logger.info("LLM downloaded successfully")
        case .failed(let e):
            modelStates[.llm] = .error(e.description)
            self.error = "LLM download failed: \(e.description)"
            logger.error("LLM download failed: \(e.description)")
        default:
            modelStates[.llm] = .notDownloaded
        }
    }

    // MARK: - Search model Download (ModelDownloader: resume, sha256, preflight)

    private func downloadSearch() async {
        modelStates[.search] = .downloading(progress: 0)
        let downloader = ModelDownloader.shared
        let spec = EmbedderModel.spec
        let bag = downloader.$downloads.sink { [weak self] items in
            guard let it = items.first(where: { $0.id == spec.id }), case .downloading = self?.modelStates[.search] ?? .notDownloaded else { return }
            self?.modelStates[.search] = .downloading(progress: it.progress)
        }
        defer { bag.cancel() }
        downloader.enqueue(spec)
        let result = await downloader.wait(id: spec.id)
        switch result?.state {
        case .done:
            EmbedderModel.shared.refresh()
            modelStates[.search] = EmbedderModel.shared.state == .ready ? .downloaded : .error("Search model file incomplete after download")
            logger.info("Search model downloaded successfully")
        case .failed(let e):
            modelStates[.search] = .error(e.description)
            self.error = "Search model download failed: \(e.description)"
            logger.error("Search model download failed: \(e.description)")
        default:
            modelStates[.search] = .notDownloaded
        }
    }

    // MARK: - STT Download (FluidAudio with progress)

    private func downloadSTT() async {
        modelStates[.stt] = .downloading(progress: 0)

        do {
            try await DownloadUtils.downloadRepo(.parakeetEou320, to: ModelRegistry.modelsDirectory) { [weak self] progress in
                Task { @MainActor in
                    self?.modelStates[.stt] = .downloading(progress: progress.fractionCompleted)
                }
            }
            modelStates[.stt] = ModelRegistry.sttComplete() ? .downloaded : .error("STT files incomplete after download")
            logger.info("STT models downloaded successfully")
        } catch {
            modelStates[.stt] = .error(error.localizedDescription)
            self.error = "STT download failed: \(error.localizedDescription)"
            logger.error("STT download failed: \(error.localizedDescription)")
        }
    }

    // MARK: - TTS Download (FluidAudio PocketTTS with progress)

    private func downloadTTS() async {
        modelStates[.tts] = .downloading(progress: 0)

        do {
            _ = try await PocketTtsResourceDownloader.ensureModels(directory: ModelRegistry.ttsBaseDirectory) { [weak self] progress in
                Task { @MainActor in
                    self?.modelStates[.tts] = .downloading(progress: progress.fractionCompleted)
                }
            }
            // The default voice is part of "complete": fetch it with the models.
            _ = try await PocketTtsResourceDownloader.ensureVoice(
                ModelRegistry.ttsBootVoice, repoDirectory: ModelRegistry.ttsRepoDirectory(base: ModelRegistry.ttsBaseDirectory))
            modelStates[.tts] = ModelRegistry.ttsComplete() ? .downloaded : .error("TTS files incomplete after download")
            logger.info("TTS models downloaded successfully")
            // The stateful FlowLM (iOS 18+) comes with them. It is an optimisation: the legacy models already speak,
            // so a failure here is logged and never fails the TTS download.
            let repo = ModelRegistry.ttsRepoDirectory(base: ModelRegistry.ttsBaseDirectory)
            if ModelRegistry.statefulTTSWanted(repo: repo) {
                do {
                    try await PocketTtsStatefulDownloader.ensure(repoDirectory: repo)
                    logger.info("Stateful TTS model downloaded successfully")
                } catch {
                    logger.error("Stateful TTS model download failed: \(error.localizedDescription)")
                }
            }
        } catch {
            modelStates[.tts] = .error(error.localizedDescription)
            self.error = "TTS download failed: \(error.localizedDescription)"
            logger.error("TTS download failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    func deleteAllModels() {
        try? FileManager.default.removeItem(at: ModelRegistry.modelsDirectory)
        try? FileManager.default.createDirectory(at: ModelRegistry.modelsDirectory, withIntermediateDirectories: true)
        // Also clear the PocketTTS models (persistent copy and any legacy Caches copy).
        try? FileManager.default.removeItem(at: ModelRegistry.ttsBaseDirectory)
        if let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: cachesDir.appendingPathComponent("fluidaudio"))
        }
        checkExistingModels()
    }
}
