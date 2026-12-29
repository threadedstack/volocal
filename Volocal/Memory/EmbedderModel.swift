import Foundation

private let logger = VLog.logger("embed")

/// The search model file and its state on this device (context plan 4.9). It is not a chat model: it never appears
/// in the Brain list. It is the fourth required model: downloaded with the other three, loaded while the loading screen
/// is up, ahead of the chat model, and never freed.
@MainActor
final class EmbedderModel: ObservableObject {
    static let shared = EmbedderModel()

    nonisolated static let repo = "CompendiumLabs/bge-small-en-v1.5-gguf"
    nonisolated static let file = "bge-small-en-v1.5-q8_0.gguf"
    nonisolated static let sizeBytes: Int64 = 36_806_944
    nonisolated static let sha256 = "ec38e8da142596baa913124ae50550de284b6916bf59577ef2f0cb9660c2f514"
    /// Stored with every vector; vectors of another model are ignored by search.
    nonisolated static let modelID = "bge-small-en-v1.5-q8_0"
    nonisolated static let dims = 384
    /// bge v1.5: only the query gets this instruction.
    nonisolated static let queryPrefix = "Represent this sentence for searching relevant passages: "
    /// Two CPU threads, so STT and TTS keep theirs.
    nonisolated static let threads = 2

    nonisolated static var spec: DownloadSpec {
        DownloadSpec(repo: repo, file: file, size: sizeBytes, sha256: sha256, url: nil, companions: nil)
    }

    /// True for the search model's file, wherever it sits under the models directory.
    nonisolated static func isEmbedderFile(_ relativePath: String) -> Bool {
        (relativePath as NSString).lastPathComponent.caseInsensitiveCompare(file) == .orderedSame
    }

    enum State: Equatable {
        case notDownloaded, ready

        var label: String {
            switch self {
            case .notDownloaded: return "notDownloaded"
            case .ready: return "ready"
            }
        }
    }

    @Published private(set) var state: State = .notDownloaded
    /// Loaded right now (mirrors `MemoryEmbedder`).
    @Published private(set) var isLoaded = false

    private let files: ModelFileStore
    private let embedder: MemoryEmbedder

    init(files: ModelFileStore = .shared, embedder: MemoryEmbedder = .shared) {
        self.files = files
        self.embedder = embedder
        refresh()
    }

    var fileURL: URL { files.finalURL(repo: Self.repo, file: Self.file) }
    /// Path of the verified file, nil when it is not on this device.
    var path: String? { state == .ready ? fileURL.path : nil }

    func refresh() {
        state = files.size(of: fileURL) == Self.sizeBytes ? .ready : .notDownloaded
    }

    /// Loads the model (a second call finds it loaded). Throws when the file is not on this device or cannot be loaded.
    func load() async throws {
        refresh()
        guard let path else { throw EmbedderError("the search model is not on this device") }
        do {
            try await embedder.load(path: path)
        } catch {
            logger.error("[embed] load failed: \(String(describing: error))")
            throw error
        }
        isLoaded = true
    }

    var snapshot: [String: Any] {
        ["state": state.label, "loaded": isLoaded, "file": Self.file, "repo": Self.repo, "sizeBytes": Self.sizeBytes]
    }
}
