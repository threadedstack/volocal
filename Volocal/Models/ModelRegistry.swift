import Foundation
import FluidAudio

/// Central registry of all models used by Volocal.
/// Defines metadata, download sources, and local paths.
enum ModelRegistry {
    /// All model types used in the app
    enum ModelType: String, CaseIterable, Identifiable {
        case llm
        case stt
        case tts
        case search

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .llm: return "Language Model"
            case .stt: return "Speech Recognition"
            case .tts: return "Text-to-Speech"
            case .search: return "Search Model"
            }
        }

        var icon: String {
            switch self {
            case .llm: return "brain"
            case .stt: return "mic.fill"
            case .tts: return "speaker.wave.3.fill"
            case .search: return "magnifyingglass"
            }
        }

        var sizeDescription: String {
            switch self {
            case .llm: return ByteCountFormatter.string(fromByteCount: ModelCatalog.bundled.defaultEntry.sizeBytes, countStyle: .file)
            case .stt: return "~450 MB"
            case .tts: return "~600 MB"
            case .search: return ByteCountFormatter.string(fromByteCount: EmbedderModel.sizeBytes, countStyle: .file)
            }
        }

        var detail: String {
            switch self {
            case .llm: let e = ModelCatalog.bundled.defaultEntry; return "\(e.displayName) \(e.quant)"
            case .stt: return "Parakeet EOU 320"
            case .tts: return "PocketTTS"
            case .search: return "bge-small-en-v1.5"
            }
        }
    }

    // MARK: - LLM

    /// The default LLM comes from the bundled catalog (D01), so there is one source of truth.
    static var llmFilename: String { ModelCatalog.bundled.defaultEntry.hfFilename }

    static var llmBaseURL: String { "https://huggingface.co/\(ModelCatalog.bundled.defaultEntry.hfRepo)/resolve/main" }

    static var llmDownloadURL: String { ModelCatalog.bundled.defaultEntry.downloadURL.absoluteString }

    // MARK: - Paths

    static var modelsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The default LLM on disk: `hf/<author>/<repo>/<file>` (D03), else the legacy flat `models/<file>`.
    static var llmModelPath: String? { ModelFileStore.shared.locate(file: llmFilename) }
}

// MARK: - Speech models on disk (X01)


/// Where the STT and TTS models live and whether they are COMPLETE. Boot decides from these local checks alone;
/// a missing file is reported as missing and never triggers a download (downloads are explicit, behind
/// `NetworkGate`). Every required file is checked, not one sentinel, because a purge or a half download can leave
/// some files behind.
extension ModelRegistry {
    /// STT repo folder (inside `modelsDirectory`, Documents, excluded from backup, never purged by the OS).
    static var sttDirectory: URL { modelsDirectory.appendingPathComponent(Repo.parakeetEou320.folderName) }

    /// Persistent TTS base directory: Application Support, excluded from backup. iOS can purge Caches (where
    /// FluidAudio defaults), so the PocketTTS models are kept here instead.
    static var ttsBaseDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("volocal-models", isDirectory: true)
            .appendingPathComponent("tts", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        ModelFileStore.excludeFromBackup(base.deletingLastPathComponent())
        return base
    }

    /// The repo folder FluidAudio resolves for a base directory: `<base>/Models/<repo folder>`.
    static func ttsRepoDirectory(base: URL) -> URL {
        base.appendingPathComponent(PocketTtsConstants.defaultModelsSubdirectory, isDirectory: true)
            .appendingPathComponent(Repo.pocketTts.folderName, isDirectory: true)
    }

    /// Where the models used to live (FluidAudio default under Caches).
    static var legacyTTSRepoDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("fluidaudio").appendingPathComponent("Models").appendingPathComponent(Repo.pocketTts.folderName)
    }

    /// The voice every boot needs (the TTS warm-up pre-warms it), so it is part of "complete".
    static let ttsBootVoice = PocketTtsConstants.defaultVoice

    static let sttRequiredFiles: [String] = [
        ModelNames.ParakeetEOU.encoderFile, ModelNames.ParakeetEOU.decoderFile, ModelNames.ParakeetEOU.jointFile,
    ]

    /// Names of every STT file missing under `dir` (empty = complete). A `.mlmodelc` counts only with its
    /// `coremldata.bin`; `vocab.json` must be non-empty.
    static func missingSTTFiles(in dir: URL) -> [String] {
        var out = sttRequiredFiles.filter { !compiledModelPresent(dir.appendingPathComponent($0)) }
        if !nonEmptyFile(dir.appendingPathComponent(ModelNames.ParakeetEOU.vocab)) { out.append(ModelNames.ParakeetEOU.vocab) }
        return out
    }

    static func missingTTSFiles(repo: URL) -> [String] {
        var out = [ModelNames.PocketTTS.condStepFile, ModelNames.PocketTTS.flowlmStepFile,
                   ModelNames.PocketTTS.flowDecoderFile, ModelNames.PocketTTS.mimiDecoderFile]
            .filter { !compiledModelPresent(repo.appendingPathComponent($0)) }
        let consts = repo.appendingPathComponent(ModelNames.PocketTTS.constantsBinDir)
        for f in ["bos_emb.bin", "text_embed_table.bin", "tokenizer.model", "\(ttsBootVoice)_audio_prompt.bin"]
        where !nonEmptyFile(consts.appendingPathComponent(f)) { out.append("\(ModelNames.PocketTTS.constantsBinDir)/\(f)") }
        return out
    }

    /// True when the stateful FlowLM (iOS 18+) should be fetched: this OS can run it and it is not on disk yet.
    static func statefulTTSWanted(repo: URL, supported: Bool = PocketTtsStatefulDownloader.isSupportedOS) -> Bool {
        supported && !PocketTtsStatefulModel.isInstalled(in: repo)
    }

    static func ttsVoiceOnDisk(_ voice: String) -> Bool {
        let name = voice.filter { $0.isLetter || $0.isNumber || $0 == "_" }
        return nonEmptyFile(ttsRepoDirectory(base: ttsBaseDirectory)
            .appendingPathComponent(ModelNames.PocketTTS.constantsBinDir).appendingPathComponent("\(name)_audio_prompt.bin"))
    }

    static func sttComplete() -> Bool { missingSTTFiles(in: sttDirectory).isEmpty }
    static func ttsComplete() -> Bool { missingTTSFiles(repo: ttsRepoDirectory(base: ttsBaseDirectory)).isEmpty }

    private static func compiledModelPresent(_ url: URL) -> Bool {
        nonEmptyFile(url.appendingPathComponent("coremldata.bin"))
    }

    private static func nonEmptyFile(_ url: URL) -> Bool {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0) > 0
    }

    /// One-time move of complete PocketTTS models from Caches to the persistent directory. Never overwrites a
    /// complete persistent copy; a purged or partial legacy copy is left alone (nothing to move).
    @discardableResult
    static func migrateLegacyTTS() -> Bool {
        guard let legacy = legacyTTSRepoDirectory, FileManager.default.fileExists(atPath: legacy.path) else { return false }
        let dest = ttsRepoDirectory(base: ttsBaseDirectory)
        guard !missingTTSFiles(repo: dest).isEmpty, missingTTSFiles(repo: legacy).isEmpty else { return false }
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: legacy, to: dest)
            VLog.logger("models").info("[models] migrated tts caches->appsupport")
            return true
        } catch {
            VLog.logger("models").error("[models] tts migration failed: \(error.localizedDescription)")
            return false
        }
    }
}
