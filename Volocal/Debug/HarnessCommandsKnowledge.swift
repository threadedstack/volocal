#if DEBUG
import Foundation

/// K01 harness commands: `knowledge_run`.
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
                offline: { _ in nil }))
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
    }
}
#endif
