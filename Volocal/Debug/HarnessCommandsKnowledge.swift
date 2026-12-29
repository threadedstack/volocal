#if DEBUG
import Foundation
import QuartzCore

/// Knowledge harness commands: `knowledge_run` (K01, with the offline source of K02), `knowledge_install`, `knowledge_remove`, `knowledge_packs`,
/// `knowledge_calibrate`.
@MainActor
enum HarnessCommandsKnowledge {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        // knowledge_run {query, key?, web?}: one `knowledge_search` call through the tool loop, as the model's call would run, without a
        // spoken turn. `key` sets the Brave key ("" removes it); `web` points the request at a stand-in server ("" goes back to Brave).
        // Returns the result's kind and text, the time it took, whether a key is set and what the network gate counted for the web.
        h.register("knowledge_run") { args in
            if let key = args["key"] as? String { try BraveKey.set(key) }
            if let web = args["web"] as? String { BraveSearch.endpointOverride = web.isEmpty ? nil : URL(string: web) }
            let out: [String: Any] = ["keySet": BraveKey.get() != nil, "endpointOverridden": BraveSearch.endpointOverride != nil]
            guard let query = args["query"] as? String else { return out }
            let tool = KnowledgeTool(sources: .init(
                webReady: KnowledgeTool.liveWebReady,
                web: KnowledgeTool.liveWeb(embedding: .live),
                offline: { try await KnowledgeLive.offline($0) }))
            let registry = ToolRegistry()
            registry.register(tool)
            let loop = ToolLoop(registry: registry)
            let before = NetworkGate.shared.checks["search", default: 0]
            let t0 = CFAbsoluteTimeGetCurrent()
            let call = ToolCall(name: tool.name, args: [ToolArg(key: "query", value: .string(query))])
            guard let r = await loop.run([call], context: ToolContext()).first else { throw HarnessError("no result") }
            var res = out
            res["kind"] = r.kind.rawValue
            res["text"] = r.text ?? ""
            res["ms"] = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            res["webAttempts"] = NetworkGate.shared.checks["search", default: 0] - before
            res["offline"] = NetworkGate.shared.isOffline
            return res
        }

        let store = KnowledgeLive.store

        func documents(_ path: String) -> URL {
            FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(path)
        }

        func packJSON(_ p: InstalledKnowledgePack) -> [String: Any] {
            ["id": p.id, "title": p.title, "articles": p.articles, "passages": p.passages, "state": p.state, "dataDate": p.dataDate,
             "downloadBytes": p.downloadBytes, "installedBytes": p.installedBytes,
             "passageBlock": [p.passageBlock.lowerBound, p.passageBlock.upperBound], "articleBlock": [p.articleBlock.lowerBound, p.articleBlock.upperBound]]
        }

        // knowledge_install {file}: installs a pack file the Mac pushed into the app's Documents (`scripts/device.sh push`) with the store's own
        // install, which deletes the file. Returns the pack's row and how long the install took.
        h.register("knowledge_install") { args in
            guard let file = args["file"] as? String else { throw HarnessError("missing file") }
            try await KnowledgeLive.open()
            let t0 = CACurrentMediaTime()
            let pack = try await store.installPack(file: documents(file))
            return ["pack": packJSON(pack), "ms": (CACurrentMediaTime() - t0) * 1000]
        }

        // knowledge_remove {id}: removes an installed pack as the Settings screen's Remove does.
        h.register("knowledge_remove") { args in
            guard let id = args["id"] as? String else { throw HarnessError("missing id") }
            try await KnowledgeLive.open()
            try await store.removePack(id: id)
            return ["packs": try await store.installedPacks().map(packJSON), "fileBytes": await store.fileSize(), "freeBytes": await store.freeBytes()]
        }

        // knowledge_packs: the installed packs, and the store's counts and size.
        h.register("knowledge_packs") { _ in
            try await KnowledgeLive.open()
            return ["packs": try await store.installedPacks().map(packJSON), "passages": await store.count("search"), "vectors": await store.count("vectors"),
                    "articles": await store.count("articles"), "fileBytes": await store.fileSize(), "freeBytes": await store.freeBytes(),
                    "cut": KnowledgeCalibration.shipped?.cut ?? NSNull(), "calibrationForThisApp": KnowledgeCalibration.shipped?.isForThisApp ?? false]
        }

        // knowledge_calibrate {questions: [String], top?: Int}: each question through the app's own offline search with the cut off. Returns, per question,
        // the top rows of the one ranked list (passage number, closeness, whether it is sized for a result, its text), the highest closeness among
        // the sized rows of the whole list, and the timings. `scripts/knowledge/calibrate.py` fits the cut from these.
        h.register("knowledge_calibrate") { args in
            guard let questions = args["questions"] as? [String] else { throw HarnessError("missing questions") }
            let top = args["top"] as? Int ?? 50
            try await KnowledgeLive.open()
            let search = KnowledgeLive.search(cut: 0)
            var results: [[String: Any]] = []
            for q in questions {
                let t0 = CACurrentMediaTime()
                let ranking = try await search.rank(q)
                let ms = (CACurrentMediaTime() - t0) * 1000
                var rows: [[String: Any]] = []
                for row in ranking.rows.prefix(top) {
                    let p = try await store.passage(row.passage)
                    let words = EmbeddingJob.wordCount(p?.text ?? "")
                    rows.append(["passage": row.passage, "cosine": Double(row.cosine ?? -1), "sized": KnowledgeSearch.wordBounds.contains(words),
                                 "words": words, "title": p?.title ?? "", "text": p?.text ?? ""])
                }
                let highest = try await search.highestSizedCosine(ranking)
                results.append(["query": q, "rows": rows, "highestSized": highest.map { Double($0) } ?? NSNull(), "rowsInList": ranking.rows.count,
                                "candidateArticles": ranking.candidateArticles, "articlesScanned": ranking.articlesScanned,
                                "passagesScanned": ranking.passagesScanned, "keywordRows": ranking.keywordRows, "ms": ms])
            }
            return ["model": ["name": EmbedderModel.modelID, "version": EmbedderModel.sha256], "packFormat": KnowledgePackMeta.formatVersion,
                    "packs": try await store.installedPacks().map(\.id), "results": results]
        }
    }
}
#endif
