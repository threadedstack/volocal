#if DEBUG
import Foundation

/// D02 harness: `hf_search {q, limit, sort?, next?}` and `hf_files {repo}` against the real HuggingFace API.
@MainActor
enum HarnessCommandsHF {
    static func install() {
        let h = Harness.shared
        h.register("hf_search") { args in
            let q = (args["q"] as? String) ?? ""
            let limit = (args["limit"] as? NSNumber)?.intValue ?? 5
            let next = (args["next"] as? String).flatMap(URL.init(string:))
            let t0 = Date()
            do {
                let page = try await HFClient.shared.search(query: q, sort: (args["sort"] as? String) ?? "downloads", limit: limit, nextLink: next)
                let rows: [[String: Any]] = page.items.map { m in
                    var r: [String: Any] = ["id": m.id, "downloads": m.downloads, "likes": m.likes, "gated": m.gated, "tags": m.tags]
                    if let g = m.gguf {
                        r["ggufTotalBytes"] = g.total ?? NSNull()
                        r["ggufFileBytes"] = g.totalFileSize ?? NSNull()
                        r["architecture"] = g.architecture ?? NSNull()
                        r["contextLength"] = g.contextLength ?? NSNull()
                    }
                    return r
                }
                return ["count": rows.count, "items": rows, "next": page.nextLink?.absoluteString ?? NSNull(), "ms": Int(Date().timeIntervalSince(t0) * 1000)]
            } catch let e as HFError { throw HarnessError("hf_search: \(e)") }
        }
        h.register("hf_files") { args in
            guard let repo = args["repo"] as? String else { throw HarnessError("missing repo") }
            do {
                let files = try await HFClient.shared.tree(repo: repo)
                let spec = try? await HFClient.shared.ggufSpecs(repo: repo)
                func row(_ f: HFFile) -> [String: Any] {
                    ["path": f.path, "sizeBytes": f.size, "sha256": f.sha256 ?? NSNull(), "quant": f.quant ?? NSNull(),
                     "shard": f.isShard, "mmproj": f.isMMProj, "selectable": f.isSelectableModel]
                }
                var out: [String: Any] = ["repo": repo, "fileCount": files.count,
                                          "models": HFParse.selectableModels(files).map(row),
                                          "excluded": files.filter { $0.isGGUF && !$0.isSelectableModel }.map(row)]
                if let spec {
                    let g: [String: Any] = ["totalBytes": spec.info.total ?? NSNull(), "architecture": spec.info.architecture ?? NSNull(),
                                            "contextLength": spec.info.contextLength ?? NSNull(), "hasChatTemplate": spec.info.chatTemplate != nil, "gated": spec.gated]
                    out["gguf"] = g
                }
                return out
            } catch let e as HFError { throw HarnessError("hf_files: \(e)") }
        }
    }
}
#endif
