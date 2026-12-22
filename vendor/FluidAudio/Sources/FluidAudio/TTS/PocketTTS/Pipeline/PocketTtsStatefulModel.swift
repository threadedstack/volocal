import Foundation

/// The stateful FlowLM model (`flowlm_stateful.mlmodelc`): `cond_step` and `flowlm_step` merged into one
/// multifunction CoreML program (iOS 18+) whose KV caches are `MLState`, so nothing is copied per call.
/// This file holds what does not need CoreML: where the model lives, its file list, the prefill chunk arithmetic.
public enum PocketTtsStatefulModel {
    /// Directory name beside the other PocketTTS models in the repo folder.
    public static let directoryName = "flowlm_stateful.mlmodelc"

    /// Where the release assets live (flattened names, see `files`).
    public static let baseURL = URL(string: "https://github.com/threadedstack/volocal/releases/download/tts-stateful-v1/")!

    /// Path of each file inside the `.mlmodelc` directory.
    public static let relativeFiles: [String] = [
        "coremldata.bin", "metadata.json", "model.mil", "weights/weight.bin", "analytics/coremldata.bin",
    ]

    /// Release asset name for a relative path: `flowlm_stateful__` + the path with `/` as `__`.
    public static func assetName(for relativePath: String) -> String {
        "flowlm_stateful__" + relativePath.replacingOccurrences(of: "/", with: "__")
    }

    /// (asset name, relative path) of the five files.
    public static var files: [(asset: String, relative: String)] {
        relativeFiles.map { (assetName(for: $0), $0) }
    }

    public static func modelURL(in repoDirectory: URL) -> URL {
        repoDirectory.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// True when every file of the model is on disk and non-empty. Installs are atomic, so a partial model
    /// never exists; the check is still per file so a damaged copy is never loaded.
    public static func isInstalled(in repoDirectory: URL) -> Bool {
        let dir = modelURL(in: repoDirectory)
        return relativeFiles.allSatisfy { rel in
            ((try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(rel).path)[.size] as? Int) ?? 0) > 0
        }
    }

    /// `UserDefaults` `tts.model` = `legacy` forces the cond_step / flowlm_step pair even when this model is present.
    public static var forcedLegacy: Bool { UserDefaults.standard.string(forKey: "tts.model") == "legacy" }
}

/// Chunking of conditioning tokens for the stateful `prefill` function: it takes exactly 16 tokens per call.
public enum PocketTtsStatefulPrefill {
    public static let chunkTokens = 16

    /// One prefill call: `count` real tokens starting at token `start` of the source, written at cache slot `position`.
    public struct Chunk: Equatable, Sendable {
        public let start: Int
        public let count: Int
        public let position: Int
        public init(start: Int, count: Int, position: Int) { self.start = start; self.count = count; self.position = position }
    }

    /// The prefill calls for `tokenCount` tokens when the next free cache slot is `startPosition`. The last chunk
    /// may hold fewer than 16 real tokens (it is zero-padded) and the position advances by the real count only.
    public static func plan(tokenCount: Int, startPosition: Int) -> [Chunk] {
        var out: [Chunk] = []
        var start = 0
        while start < tokenCount {
            let n = min(chunkTokens, tokenCount - start)
            out.append(Chunk(start: start, count: n, position: startPosition + start))
            start += n
        }
        return out
    }

    /// Fills a `[16, dim]` buffer for `chunk`: real tokens copied in by `copyToken(tokenIndex, destination)`, rest zero.
    public static func fill(
        _ buffer: UnsafeMutablePointer<Float>, dim: Int, chunk: Chunk,
        copyToken: (Int, UnsafeMutablePointer<Float>) -> Void
    ) {
        buffer.update(repeating: 0, count: chunkTokens * dim)
        for i in 0..<chunk.count { copyToken(chunk.start + i, buffer + i * dim) }
    }

    /// Whether the slice a chunk writes (always 16 slots) fits the cache.
    public static func fits(_ chunk: Chunk, capacity: Int) -> Bool {
        chunk.position + chunkTokens <= capacity
    }
}
