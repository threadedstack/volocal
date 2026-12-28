import Foundation

private let logger = VLog.logger("tool")

/// `knowledge_search`: facts and general knowledge, from the web (Brave) or, with no connection, from the installed knowledge packs
/// (knowledge search plan, section 2). Always offered, also offline. Not `final`: the model speaks after reading the result.
/// The result is one line of JSON with at most 3 results; the tool bounds its own output, so the loop never cuts it.
final class KnowledgeTool: Tool {
    /// Where the tool gets its inputs, wired in one place (as `MemoryTool.Sources`).
    struct Sources: Sendable {
        /// Whether the web is asked at all: the phone is not known to be offline and a key is set.
        var webReady: @Sendable () -> Bool
        /// The web results of a question, closest first; empty = the web works and has no useful match. Throws when the web could not answer.
        var web: @Sendable (String) async throws -> [KnowledgeResult]
        /// The packs' results of a question, best first; nil = no pack is installed. Throws on a database error.
        var offline: @Sendable (String) async throws -> [KnowledgeResult]?
    }

    let name = "knowledge_search"
    let description = KnowledgeToolText.description
    let schema = ToolSchema(fields: [ToolField(name: "query", kind: .string)])
    let maxResultChars = Int.max
    @MainActor var enabled: Bool { true }

    static let maxResults = 3

    private let sources: Sources
    init(sources: Sources) { self.sources = sources }

    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult {
        func result(_ kind: ToolResult.Kind, _ text: String) -> ToolResult { ToolResult(callID: call.id, name: name, kind: kind, text: text) }
        var query = ""
        if case .string(let s)? = call.arg("query") { query = s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if Task.isCancelled { return result(.cancelled, "cancelled") }
        if sources.webReady() {
            do {
                let r = try await sources.web(query)
                if Task.isCancelled { return result(.cancelled, "cancelled") }
                logger.info("[tool] knowledge_search source=web results=\(r.count)")
                return result(.ok, Self.line(source: "web", r))
            } catch {
                if Task.isCancelled || error is CancellationError { return result(.cancelled, "cancelled") }
                logger.info("[tool] knowledge_search web unreachable: \(String(describing: error))")
            }
        }
        do {
            let r = try await sources.offline(query)
            if Task.isCancelled { return result(.cancelled, "cancelled") }
            guard let r else {
                logger.info("[tool] knowledge_search no pack installed")
                return result(.error, KnowledgeToolText.noKnowledge)
            }
            logger.info("[tool] knowledge_search source=offline results=\(r.count)")
            return result(.ok, Self.line(source: "offline", r))
        } catch {
            if Task.isCancelled || error is CancellationError { return result(.cancelled, "cancelled") }
            logger.error("[tool] knowledge_search packs failed: \(String(describing: error))")
            return result(.error, KnowledgeToolText.noKnowledge)
        }
    }

    /// `{"source": "web", "results": [{"title": "...", "text": "..."}]}`: one line, the spacing of `json.dumps`.
    static func line(source: String, _ results: [KnowledgeResult]) -> String {
        ToolJSON.dumps(.obj(["source": .string(source),
                             "results": .array(results.prefix(maxResults).map { .obj(["title": .string($0.title), "text": .string($0.text)]) })]))
    }
}

/// The words `knowledge_search` shows the model. Exact: the model was trained on them.
enum KnowledgeToolText {
    static let description = "Look up facts and general knowledge, like an encyclopedia. Searches the web, or an offline encyclopedia when there is no connection. Call it for any question about facts, and to check whether something is true. Do not call it for sums, chat, opinions, or things another tool does."
    static let noKnowledge = "{\"error\": \"no connection, no offline knowledge installed\"}"
}

extension KnowledgeTool {
    /// The web source of the live tool: the user's key, one request to Brave inside its timeout, the shaping with the shared search model.
    /// Throws whenever the web could not answer (no key, no calibration, any status but 200, an unreadable body, a failed embedding).
    static func liveWeb(embedding: BraveSearch.Embedding,
                        send: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = BraveSearch.liveSend) -> @Sendable (String) async throws -> [KnowledgeResult] {
        { query in
            guard let key = BraveKey.get() else { throw BraveSearch.Failure.noKey }
            guard let cut = WebCalibration.shipped?.cut else { throw BraveSearch.Failure.noCalibration }
            let pages = try await BraveSearch.fetch(query: query, key: key, send: send)
            return try await BraveSearch.shape(pages, query: query, cut: cut, embedding: embedding)
        }
    }

    /// The phone is not known to be offline and a key is set.
    static func liveWebReady() -> Bool { !NetworkGate.shared.isOffline && BraveKey.get() != nil }
}

extension BraveSearch.Embedding {
    /// The shared search model: the query as memory search embeds a query, a passage as stored text.
    static let live = BraveSearch.Embedding(
        query: { text in
            guard let v = await MemoryEmbedder.shared.embedQuery(text) else { throw EmbedderError("the search model is not loaded") }
            return v
        },
        passage: { text in try await MemoryEmbedder.shared.embed(text, query: false) })
}
