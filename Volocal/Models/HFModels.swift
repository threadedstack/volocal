import Foundation

/// D02: HuggingFace API value types and the pure parsing functions behind `HFClient` (fixture-testable, no I/O).

struct HFGGUFInfo: Codable, Equatable, Sendable {
    var total: Int64?
    var totalFileSize: Int64?
    var architecture: String?
    var contextLength: Int?
    var chatTemplate: String?
    var bosToken: String?
    var eosToken: String?
}

struct HFModelSummary: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var author: String
    var downloads: Int
    var likes: Int
    var gated: Bool
    var lastModified: String?
    var tags: [String]
    var gguf: HFGGUFInfo?
}

struct HFSearchPage: Equatable, Sendable {
    var items: [HFModelSummary]
    /// Absolute https://huggingface.co URL of the next page (from the `Link: rel="next"` header), nil on the last page.
    var nextLink: URL?
}

/// One file in a repo tree. `sha256` is the LFS oid (nil for non-LFS files); `size` is the LFS size when present.
struct HFFile: Codable, Equatable, Sendable, Identifiable {
    var path: String
    var size: Int64
    var sha256: String?
    var id: String { path }
    var isGGUF: Bool { path.lowercased().hasSuffix(".gguf") }
    var isMMProj: Bool { HFParse.isMMProj(path) }
    var isShard: Bool { HFParse.isShard(path) }
    /// Download-able single-file model weights: a .gguf that is not a shard piece and not a vision projector.
    var isSelectableModel: Bool { isGGUF && !isShard && !isMMProj }
    /// Quantization label parsed from the file name (`Q4_K_M`, `IQ3_XS`, `BF16`...), nil when absent.
    var quant: String? { HFParse.quant(path) }
}

struct HFGGUFSpec: Equatable, Sendable {
    var repo: String
    var info: HFGGUFInfo
    var gated: Bool
}

enum HFError: Error, Equatable, CustomStringConvertible, Sendable {
    case http(status: Int, message: String)
    case unauthorized(gated: Bool)
    case notFound
    case rateLimited(retryAfter: Int?)
    case decoding(String)
    case badURL(String)
    case transport(String)
    case offline

    var description: String {
        switch self {
        case .http(let s, let m): return "HTTP \(s)\(m.isEmpty ? "" : ": \(m)")"
        case .unauthorized(let g): return g ? "gated repo: accept the license on huggingface.co and set an HF token" : "unauthorized: HF token missing or invalid"
        case .notFound: return "not found"
        case .rateLimited(let r): return "rate limited" + (r.map { " (retry in \($0)s)" } ?? "")
        case .decoding(let m): return "bad response: \(m)"
        case .badURL(let m): return "bad URL: \(m)"
        case .transport(let m): return "network error: \(m)"
        case .offline: return "offline"
        }
    }
}

enum HFParse {
    /// PocketPal `RE_GGUF_SHARD_FILE`: `<prefix>-00001-of-00003.gguf`.
    static let shardRegex = try! NSRegularExpression(pattern: #"^(.*?)-(\d{5})-of-(\d{5})\.gguf$"#)
    private static let quantRegex = try! NSRegularExpression(
        pattern: #"(?:^|[-_.])((?:I?Q\d(?:_[A-Z0-9]+)*|BF16|F16|F32|MXFP4(?:_MOE)?))(?=[-_.]|$)"#, options: [.caseInsensitive])

    static func isShard(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return shardRegex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    /// PocketPal `MMProjRegex` (`src/utils/multimodalPatterns.ts`): `[-_.]*mmproj[-_.].+\.gguf`, case-insensitive.
    private static let mmprojRegex = try! NSRegularExpression(pattern: #"[-_.]*mmproj[-_.].+\.gguf$"#, options: [.caseInsensitive])

    /// Vision projector companions (`mmproj-*.gguf`, `*-mmproj-*.gguf`) are not chat models.
    static func isMMProj(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return mmprojRegex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    // MARK: Vision projectors (PocketPal `multimodalHelpers.ts`)

    /// V01: the projector files of a repo tree (a repo with at least one is a vision repo).
    static func projectors(_ files: [HFFile]) -> [HFFile] { files.filter(\.isMMProj) }
    static func isVisionRepo(_ files: [HFFile]) -> Bool { files.contains(where: \.isMMProj) }

    private static let fpPrecisionRegex = try! NSRegularExpression(pattern: #"\b(f16|bf16|f32)\b"#)
    private static let quantPrecisionRegex = try! NSRegularExpression(pattern: #"\b[iq]?(q[1-8])(?:[_\-a-z0-9]*)?\b"#)
    /// PocketPal `QUANT_ORDER`, lowest to highest quality.
    static let quantOrder = ["q1", "q2", "q3", "q4", "q5", "q6", "q8", "bf16", "f16", "f32"]

    /// PocketPal `extractModelPrecision`: `f16`/`bf16`/`f32` as is, any quantised name reduced to `q1`...`q8`.
    static func precision(_ filename: String) -> String? {
        let lower = filename.lowercased()
        let r = NSRange(lower.startIndex..., in: lower)
        for re in [fpPrecisionRegex, quantPrecisionRegex] {
            if let m = re.firstMatch(in: lower, range: r), let g = Range(m.range(at: 1), in: lower) { return String(lower[g]) }
        }
        return nil
    }

    /// PocketPal `getQuantRank`: index in `quantOrder`, -1 when unknown.
    static func quantRank(_ level: String) -> Int { quantOrder.firstIndex(of: level.lowercased()) ?? -1 }

    /// PocketPal `getRecommendedProjectionModel`: the only projector; else the one with the model's exact precision; else the
    /// closest higher-quality one; else the highest quality. `nil` when there is none.
    ///
    /// One deliberate deviation: a `bf16` projector is left out, whatever the model's own precision, while an `f16` or `f32` one exists
    /// (the iPhone 13 Pro Max's A15 GPU has no bf16 support in Metal). PocketPal ranks
    /// bf16 just below f16, so for a Q4 model it would pick bf16 (closest above Q4); this app pins the f16 projector in its
    /// catalog (`mmproj-Qwen_Qwen3.5-2B-f16.gguf`), so a repo's default must agree with it instead of switching format.
    static func defaultProjector(for modelFile: String, in files: [HFFile]) -> HFFile? {
        let all = projectors(files)
        if all.count <= 1 { return all.first }
        func prec(_ f: HFFile) -> String? { precision((f.path as NSString).lastPathComponent) }
        let q = precision((modelFile as NSString).lastPathComponent)
        let nonBF = all.filter { prec($0) != "bf16" }
        let projs = (nonBF.contains { ["f16", "f32"].contains(prec($0) ?? "") }) ? nonBF : all
        func rank(_ f: HFFile) -> Int { quantRank(prec(f) ?? "") }
        let highest = projs.enumerated().max { a, b in
            rank(a.element) != rank(b.element) ? rank(a.element) < rank(b.element) : a.offset > b.offset
        }!.element
        guard let q, quantRank(q) != -1 else { return highest }
        let llmRank = quantRank(q)
        if let exact = projs.first(where: { prec($0) == q }) { return exact }
        // Smallest non-negative rank distance; ties keep tree order.
        let higher = projs.enumerated().filter { rank($0.element) >= llmRank }
            .min { (rank($0.element) - llmRank, $0.offset) < (rank($1.element) - llmRank, $1.offset) }
        return higher?.element ?? highest
    }

    static func quant(_ path: String) -> String? {
        var name = (path as NSString).lastPathComponent
        if name.lowercased().hasSuffix(".gguf") { name = String(name.dropLast(5)) }
        // Last match wins: `Qwen3-1.7B-Q4_K_M` must not read `1.7B` as a quant.
        let ms = quantRegex.matches(in: name, range: NSRange(name.startIndex..., in: name))
        guard let m = ms.last, let r = Range(m.range(at: 1), in: name) else { return nil }
        return String(name[r]).uppercased()
    }

    /// `Link: <url>; rel="next", <url2>; rel="prev"` -> the next URL. Only an https huggingface.co URL is accepted so a
    /// hostile header can never redirect the client (and its token) elsewhere.
    static func nextLink(from header: String?) -> URL? {
        guard let header else { return nil }
        for part in header.split(separator: ",") {
            let segs = part.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard segs.count >= 2, segs[0].hasPrefix("<"), segs[0].hasSuffix(">"),
                  segs.dropFirst().contains(where: { $0.replacingOccurrences(of: " ", with: "").lowercased() == #"rel="next""# }) else { continue }
            let raw = String(segs[0].dropFirst().dropLast())
            if let u = URL(string: raw), HFClient.isTrusted(u) { return u }
        }
        return nil
    }

    private static func gguf(_ o: [String: Any]) -> HFGGUFInfo {
        func i64(_ k: String) -> Int64? { (o[k] as? NSNumber)?.int64Value }
        return HFGGUFInfo(total: i64("total"), totalFileSize: i64("totalFileSize"), architecture: o["architecture"] as? String,
                          contextLength: (o["context_length"] as? NSNumber)?.intValue, chatTemplate: o["chat_template"] as? String,
                          bosToken: o["bos_token"] as? String, eosToken: o["eos_token"] as? String)
    }

    private static func summary(_ o: [String: Any]) -> HFModelSummary? {
        guard let id = (o["id"] as? String) ?? (o["modelId"] as? String), !id.isEmpty else { return nil }
        let gated: Bool = (o["gated"] as? Bool) ?? ((o["gated"] as? String) != nil)
        return HFModelSummary(id: id, author: id.split(separator: "/").first.map(String.init) ?? "",
                              downloads: (o["downloads"] as? NSNumber)?.intValue ?? 0, likes: (o["likes"] as? NSNumber)?.intValue ?? 0,
                              gated: gated, lastModified: o["lastModified"] as? String, tags: (o["tags"] as? [String]) ?? [],
                              gguf: (o["gguf"] as? [String: Any]).map(gguf))
    }

    static func search(_ data: Data, linkHeader: String?) throws -> HFSearchPage {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw HFError.decoding("search: expected an array") }
        return HFSearchPage(items: arr.compactMap(summary), nextLink: nextLink(from: linkHeader))
    }

    /// Tree entries -> files (directories dropped). Size and sha256 come from `lfs` when present (the true file size and
    /// the content hash the downloader verifies); plain git blobs keep their own size and have no sha256.
    static func tree(_ data: Data) throws -> [HFFile] {
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw HFError.decoding("tree: expected an array") }
        return arr.compactMap { o in
            guard (o["type"] as? String) == "file", let path = o["path"] as? String else { return nil }
            let lfs = o["lfs"] as? [String: Any]
            let size = (lfs?["size"] as? NSNumber)?.int64Value ?? (o["size"] as? NSNumber)?.int64Value ?? 0
            return HFFile(path: path, size: size, sha256: (lfs?["oid"] as? String)?.lowercased())
        }
    }

    static func ggufSpec(_ data: Data) throws -> HFGGUFSpec {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let m = summary(o) else { throw HFError.decoding("repo: expected an object") }
        guard let g = m.gguf else { throw HFError.decoding("repo \(m.id) has no gguf metadata") }
        return HFGGUFSpec(repo: m.id, info: g, gated: m.gated)
    }

    /// Selectable single-file GGUF models, largest-quant ordering left to the caller. Shards and mmproj are excluded.
    static func selectableModels(_ files: [HFFile]) -> [HFFile] { files.filter(\.isSelectableModel) }

    /// Merge model files from a tree with sizes: tree is authoritative; `sizes` fills any file whose tree size is 0.
    static func mergeSizes(_ files: [HFFile], sizes: [String: Int64]) -> [HFFile] {
        files.map { f in var f = f; if f.size == 0, let s = sizes[f.path] { f.size = s }; return f }
    }

    static func errorMessage(_ data: Data) -> String {
        if let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let e = o["error"] as? String { return e }
        return ""
    }
}
