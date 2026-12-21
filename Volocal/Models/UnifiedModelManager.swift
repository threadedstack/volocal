import Foundation
import FluidAudio
import os

private let logger = VLog.logger("models")

/// Unified model manager tracking download state for all 3 models (LLM, STT, TTS).
/// Downloads LLM from HuggingFace, STT and TTS via FluidAudio with progress.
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

    var llmModelPath: String? {
        ModelRegistry.llmModelPath
    }

    init() {
        let d = ModelCatalog.bundled.defaultEntry
        ModelFileStore.shared.migrateLegacy(repo: d.hfRepo, file: d.hfFilename)
        checkExistingModels()
        // D04: a delete or import changes what is on disk (deleting the default returns the LLM card to "not downloaded").
        NotificationCenter.default.addObserver(forName: .modelFilesChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkExistingModels() }
        }
    }

    private func checkExistingModels() {
        // LLM: check if GGUF file exists
        if ModelRegistry.llmModelPath != nil {
            modelStates[.llm] = .downloaded
        } else {
            modelStates[.llm] = .notDownloaded
        }

        // STT: check if Parakeet EOU models exist
        let sttDir = ModelRegistry.modelsDirectory.appendingPathComponent(Repo.parakeetEou320.folderName)
        let encoderPath = sttDir.appendingPathComponent("streaming_encoder.mlmodelc")
        if FileManager.default.fileExists(atPath: encoderPath.path) {
            modelStates[.stt] = .downloaded
        } else {
            modelStates[.stt] = .notDownloaded
        }

        // TTS: check if PocketTTS models exist in its cache directory
        if Self.pocketTTSModelsExist() {
            modelStates[.tts] = .downloaded
        } else {
            modelStates[.tts] = .notDownloaded
        }
    }

    /// Check if PocketTTS models are cached.
    /// PocketTTS stores models at ~/Library/Caches/fluidaudio/Models/pocket-tts/
    private static func pocketTTSModelsExist() -> Bool {
        guard let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return false
        }
        let repoDir = cachesDir
            .appendingPathComponent("fluidaudio")
            .appendingPathComponent("Models")
            .appendingPathComponent("pocket-tts")

        // Check for a key model file
        let condStepPath = repoDir.appendingPathComponent("cond_step.mlmodelc")
        return FileManager.default.fileExists(atPath: condStepPath.path)
    }

    // MARK: - Download

    func downloadAllModels() async {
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
        }
    }

    func retryModel(_ type: ModelRegistry.ModelType) async {
        modelStates[type] = .notDownloaded
        error = nil

        switch type {
        case .llm: await downloadLLM()
        case .stt: await downloadSTT()
        case .tts: await downloadTTS()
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

    // MARK: - STT Download (FluidAudio with progress)

    private func downloadSTT() async {
        modelStates[.stt] = .downloading(progress: 0)

        do {
            try await DownloadUtils.downloadRepo(.parakeetEou320, to: ModelRegistry.modelsDirectory) { [weak self] progress in
                Task { @MainActor in
                    self?.modelStates[.stt] = .downloading(progress: progress.fractionCompleted)
                }
            }
            modelStates[.stt] = .downloaded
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
            _ = try await PocketTtsResourceDownloader.ensureModels { [weak self] progress in
                Task { @MainActor in
                    self?.modelStates[.tts] = .downloading(progress: progress.fractionCompleted)
                }
            }
            modelStates[.tts] = .downloaded
            logger.info("TTS models downloaded successfully")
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
        // Also clear PocketTTS cache
        if let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let ttsCache = cachesDir.appendingPathComponent("fluidaudio")
            try? FileManager.default.removeItem(at: ttsCache)
        }
        checkExistingModels()
    }
}
