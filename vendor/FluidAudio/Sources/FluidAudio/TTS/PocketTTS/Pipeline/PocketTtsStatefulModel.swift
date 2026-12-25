import Foundation

/// The stateful FlowLM model (`flowlm_stateful.mlmodelc`): `cond_step` and `flowlm_step` merged into one
/// multifunction CoreML program (iOS 18+) whose KV caches are `MLState`, so nothing is copied per call.
/// This file holds what does not need CoreML: where the model lives, its file list, the prefill chunk arithmetic,
/// the `step` function's input layer.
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

    /// The input layer of the model's `step` function (latent → embedding): `weight` is `[outputs, inputs]`
    /// row-major. A NaN input element stands for the BOS embedding, as in the model.
    public struct InputLayer: Sendable {
        public let weight: [Float]
        public let bias: [Float]
        public init(weight: [Float], bias: [Float]) { self.weight = weight; self.bias = bias }
        public var outputs: Int { bias.count }
        public var inputs: Int { weight.count / bias.count }

        public func apply(latent: UnsafePointer<Float>, bos: UnsafePointer<Float>, into out: UnsafeMutablePointer<Float>) {
            let n = inputs
            withUnsafeTemporaryAllocation(of: Float.self, capacity: n) { v in
                for i in 0..<n { v[i] = latent[i].isNaN ? bos[i] : latent[i] }
                for o in 0..<outputs {
                    var sum = bias[o]
                    for i in 0..<n { sum += weight[o * n + i] * v[i] }
                    out[o] = sum
                }
            }
        }
    }

    /// Reads the `step` function's input layer from the model's own files: `model.mil` names the two constants
    /// and gives their offsets in `weights/weight.bin`.
    public static func stepInputLayer(modelURL: URL) throws -> InputLayer {
        let mil = try String(contentsOf: modelURL.appendingPathComponent("model.mil"), encoding: .utf8)
        guard let stepStart = mil.range(of: "func step<") else { throw InputLayerError.notFound("func step") }
        let step = mil[stepStart.lowerBound...]
        guard let use = step.range(of: "weight = input_linear_weight"),
            let biasStart = step[..<use.lowerBound].range(of: "linear(bias = ", options: .backwards)
        else { throw InputLayerError.notFound("input_linear") }
        let biasName = String(step[biasStart.upperBound..<use.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: ", "))
        let file = try FileHandle(forReadingFrom: modelURL.appendingPathComponent("weights/weight.bin"))
        defer { try? file.close() }
        let bias = try constant(biasName, in: step, file: file)
        let weight = try constant("input_linear_weight", in: step, file: file)
        guard !bias.isEmpty, !weight.isEmpty, weight.count % bias.count == 0 else { throw InputLayerError.notFound("input_linear shape") }
        return InputLayer(weight: weight, bias: bias)
    }

    public enum InputLayerError: Error, Equatable { case notFound(String), badBlob(String) }

    /// One fp32 constant of a function: its declaration in the MIL text gives the offset of a 64-byte blob header
    /// (sentinel, type, byte count, data offset) in the weight file.
    private static func constant(_ name: String, in function: Substring, file: FileHandle) throws -> [Float] {
        let marker = "offset = uint64("
        guard let decl = function.range(of: "> \(name) = const()"),
            let line = function[decl.upperBound...].split(separator: "\n", maxSplits: 1).first,
            line.contains("val = tensor<fp32,"),
            let at = line.range(of: marker),
            let offset = UInt64(line[at.upperBound...].prefix { $0.isNumber })
        else { throw InputLayerError.notFound(name) }
        try file.seek(toOffset: offset)
        guard let header = try file.read(upToCount: 64), header.count == 64 else { throw InputLayerError.badBlob(name) }
        let (sentinel, bytes, dataOffset): (UInt32, UInt64, UInt64) = header.withUnsafeBytes {
            ($0.loadUnaligned(as: UInt32.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 16, as: UInt64.self))
        }
        let fileSize = try file.seekToEnd()
        guard sentinel == 0xDEAD_BEEF, bytes > 0, bytes % 4 == 0, dataOffset <= fileSize, bytes <= fileSize - dataOffset else {
            throw InputLayerError.badBlob(name)
        }
        try file.seek(toOffset: dataOffset)
        guard let data = try file.read(upToCount: Int(bytes)), data.count == Int(bytes) else { throw InputLayerError.badBlob(name) }
        return data.withUnsafeBytes { raw in (0..<Int(bytes) / 4).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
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
