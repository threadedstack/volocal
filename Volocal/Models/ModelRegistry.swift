import Foundation

/// Central registry of all models used by Volocal.
/// Defines metadata, download sources, and local paths.
enum ModelRegistry {
    /// All model types used in the app
    enum ModelType: String, CaseIterable, Identifiable {
        case llm
        case stt
        case tts

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .llm: return "Language Model"
            case .stt: return "Speech Recognition"
            case .tts: return "Text-to-Speech"
            }
        }

        var icon: String {
            switch self {
            case .llm: return "brain"
            case .stt: return "mic.fill"
            case .tts: return "speaker.wave.3.fill"
            }
        }

        var sizeDescription: String {
            switch self {
            case .llm: return ByteCountFormatter.string(fromByteCount: ModelCatalog.bundled.defaultEntry.sizeBytes, countStyle: .file)
            case .stt: return "~450 MB"
            case .tts: return "~600 MB"
            }
        }

        var detail: String {
            switch self {
            case .llm: let e = ModelCatalog.bundled.defaultEntry; return "\(e.displayName) \(e.quant)"
            case .stt: return "Parakeet EOU 320"
            case .tts: return "PocketTTS"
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

    static var llmModelPath: String? {
        let path = modelsDirectory.appendingPathComponent(llmFilename).path
        guard FileManager.default.fileExists(atPath: path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64,
              size > 1024 else { return nil }
        return path
    }
}
