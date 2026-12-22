import Foundation

/// Downloads the stateful FlowLM model from the GitHub release assets (the five files, flattened names) into a
/// temporary directory beside the other models and moves it into place in one rename once every file is complete,
/// so a partial model is never visible to the loader.
public enum PocketTtsStatefulDownloader {

    private static let logger = AppLogger(category: "PocketTtsStatefulDownloader")
    private static let tempPrefix = ".flowlm_stateful.tmp-"

    public enum DownloadError: Error, LocalizedError {
        case badStatus(String, Int)
        case emptyFile(String)

        public var errorDescription: String? {
            switch self {
            case .badStatus(let f, let s): return "Stateful TTS model: \(f) returned HTTP \(s)"
            case .emptyFile(let f): return "Stateful TTS model: \(f) downloaded empty"
            }
        }
    }

    /// The model is only used on iOS 18 / macOS 15 and later, so it is only worth fetching there.
    public static var isSupportedOS: Bool {
        if #available(iOS 18.0, macOS 15.0, *) { return true }
        return false
    }

    /// Ensures `flowlm_stateful.mlmodelc` is installed in `repoDirectory`. Returns its URL.
    @discardableResult
    public static func ensure(
        repoDirectory: URL,
        baseURL: URL = PocketTtsStatefulModel.baseURL,
        session: URLSession = .shared
    ) async throws -> URL {
        let finalURL = PocketTtsStatefulModel.modelURL(in: repoDirectory)
        if PocketTtsStatefulModel.isInstalled(in: repoDirectory) { return finalURL }

        let fm = FileManager.default
        try fm.createDirectory(at: repoDirectory, withIntermediateDirectories: true)
        removeStaleTemps(in: repoDirectory)
        let temp = repoDirectory.appendingPathComponent(tempPrefix + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }

        logger.info("Downloading stateful FlowLM model...")
        let start = Date()
        for (asset, relative) in PocketTtsStatefulModel.files {
            try Task.checkCancellation()
            let dest = temp.appendingPathComponent(relative)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let (tmpFile, response) = try await session.download(from: baseURL.appendingPathComponent(asset))
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                try? fm.removeItem(at: tmpFile)
                throw DownloadError.badStatus(asset, http.statusCode)
            }
            let size = (try? fm.attributesOfItem(atPath: tmpFile.path)[.size] as? Int) ?? 0
            guard size > 0 else { try? fm.removeItem(at: tmpFile); throw DownloadError.emptyFile(asset) }
            try fm.moveItem(at: tmpFile, to: dest)
        }

        // All five files are complete: one rename publishes the model.
        if fm.fileExists(atPath: finalURL.path) { try fm.removeItem(at: finalURL) }   // a damaged copy
        do {
            try fm.moveItem(at: temp, to: finalURL)
        } catch where PocketTtsStatefulModel.isInstalled(in: repoDirectory) {
            // A concurrent download installed it first.
        }
        logger.info("Stateful FlowLM model installed in \(String(format: "%.1f", Date().timeIntervalSince(start)))s")
        return finalURL
    }

    /// Temp directories left by an interrupted download (older than an hour, so a running one is not touched).
    private static func removeStaleTemps(in dir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in items where url.lastPathComponent.hasPrefix(tempPrefix) {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(modified) > 3600 { try? fm.removeItem(at: url) }
        }
    }
}
