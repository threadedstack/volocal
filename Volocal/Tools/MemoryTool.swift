import Foundation

private let logger = VLog.logger("tool")

/// `search_memory`: searches what was said before, outside the live conversation (context plan 4.11). Reads the saved
/// timeline only: no side effects, no network. It declares no time limit (a barge-in or the end of the turn cancels it),
/// and no size limit of its own: the result is bounded by what the prompt has room for and by the time the user accepts
/// the model spending on reading it.
final class MemoryTool: Tool {
    /// Where the tool gets its inputs. Every dependency on another part of the app is here, wired in one place
    /// (`VoicePipeline.memoryToolSources`).
    struct Sources: Sendable {
        /// The search of 4.9 over the saved conversation outside the live window and outside what the memory block shows,
        /// best hit first. `limit` nil = the hits that pass the relevance gate of 4.10 (the gate lives with the search, `VoicePipeline+MemoryTool`).
        /// When the embedding call throws the gate does not exist (4.10), so the full-text ranking answers ungated, as plan 4.9 says.
        /// Throws when the timeline is not available or the search failed: that is an error to tell the model, never "nothing found".
        var search: @Sendable (_ query: String, _ from: Date?, _ to: Date?, _ limit: Int?) async throws -> [MemoryHit]
        /// Cells the prompt has left for the result (4.1); nil = not known.
        var freeCells: @Sendable () async -> Int?
        /// The model's measured prompt-read speed, tokens per second; nil = not measured yet.
        var readSpeed: @Sendable () async -> Double?
        /// The user's "Longest wait for memory", seconds; nil = no wait is set or derived yet.
        var longestWait: @Sendable () async -> TimeInterval?
        /// Tokens of a text, as the model reading it counts them.
        var tokens: @Sendable (String) async -> Int
        /// What the step this call is part of takes in the next pass around the results (the call and the framing of its entries), and how many
        /// calls share it: the result has to fit the free cells less this, or the window moves and the pass reads everything again.
        var stepCells: @Sendable () async -> (cells: Int, calls: Int) = { (0, 1) }
    }

    let name = "search_memory"
    let description = MemoryToolText.description
    let schema = ToolSchema(fields: [
        ToolField(name: "query", kind: .string, help: MemoryToolText.queryHelp),
        ToolField(name: "from", kind: .string, help: MemoryToolText.fromHelp, required: false),
        ToolField(name: "to", kind: .string, help: MemoryToolText.toHelp, required: false),
        ToolField(name: "limit", kind: .int, help: MemoryToolText.limitHelp, required: false)])
    /// The result is bounded by the budget (`bound`), so the loop's own trim must never cut it.
    let maxResultChars = Int.max
    @MainActor var enabled: Bool { true }

    private let sources: Sources
    /// Dates in `from` / `to` and in the result are days of this calendar.
    private let calendar: Calendar
    init(calendar: Calendar = .current, sources: Sources) { self.calendar = calendar; self.sources = sources }

    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult {
        func result(_ kind: ToolResult.Kind, _ text: String) -> ToolResult { ToolResult(callID: call.id, name: name, kind: kind, text: text) }
        guard case .string(let raw)? = call.arg("query"), !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return result(.error, MemoryToolText.queryRequired)
        }
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var from: Date?, to: Date?
        if let v = call.arg("from"), v != .null {
            guard case .string(let s) = v else { return result(.error, MemoryToolText.badDate("from")) }
            from = parse(s, endOfDay: false)
        }
        if let v = call.arg("to"), v != .null {
            guard case .string(let s) = v else { return result(.error, MemoryToolText.badDate("to")) }
            to = parse(s, endOfDay: true)
        }
        if let f = from, let t = to, f > t { return result(.error, MemoryToolText.fromAfterTo) }
        var limit: Int?
        if let v = call.arg("limit"), v != .null {
            switch v {
            case .int(let i): limit = i
            default: return result(.error, MemoryToolText.badLimit)
            }
            guard let l = limit, l >= 1 else { return result(.error, MemoryToolText.badLimit) }
        }
        var hits: [MemoryHit]
        do { hits = try await sources.search(query, from, to, limit) } catch {
            if Task.isCancelled || error is CancellationError { return result(.cancelled, "cancelled") }
            logger.error("[tool] search_memory failed: \(String(describing: error))")
            return result(.error, MemoryToolText.searchFailed)
        }
        if Task.isCancelled { return result(.cancelled, "cancelled") }
        // With a limit the model asked for that many; without one the hits that pass the relevance gate.
        if let limit { hits = Array(hits.prefix(limit)) }
        let free = await sources.freeCells()
        let bound = await self.bound(free: free)
        if Task.isCancelled { return result(.cancelled, "cancelled") }
        let text = await render(hits, bound: bound, free: free)
        logger.info("[tool] search_memory hits=\(hits.count) limit=\(limit.map(String.init) ?? "none") bound=\(bound.map(String.init) ?? "none") from=\(from != nil) to=\(to != nil) chars=\(text.count)")
        return result(.ok, text.isEmpty ? MemoryToolText.nothingFound : text)
    }

    /// The most tokens the result may take: the smaller of the free cells and what the model reads in the time the user
    /// accepts (`⌊v × w⌋`). A quantity not known yet does not bound (4.10: only the free cells until a read speed is
    /// measured); nil when neither is known.
    func bound(free known: Int?? = nil) async -> Int? {
        var bounds: [Int] = []
        let step = await sources.stepCells()
        let free: Int?
        if let known { free = known } else { free = await sources.freeCells() }
        // Less the step's own cells; when the free cells are not even those, they are all there is to bound by (the window moves, the answer stays right).
        if let free { bounds.append(free > step.cells ? (free - step.cells) / max(1, step.calls) : max(0, free)) }
        if let v = await sources.readSpeed(), let w = await sources.longestWait(), v > 0, w > 0 { bounds.append(Int((v * w).rounded(.down))) }
        return bounds.min()
    }

    /// Whole hits, best first, each as its dated lines in the order they were said; the best hit is kept even when it alone takes longer to read than the
    /// wait allows (it still has to fit the free cells, `free`); after it, a hit that does not fit within `bound` tokens is left out and the next, shorter one is tried.
    func render(_ hits: [MemoryHit], bound: Int?, free: Int? = nil) async -> String {
        var out = "", seen = Set<Int64>(), used = 0
        // Each block is counted once; the newline between blocks costs what it costs.
        let separator = bound == nil ? 0 : await sources.tokens("\n")
        func oneLine(_ s: String) -> String { s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
        for hit in hits {
            // A note, summary or fact is one dated line, with its kind where a turn has its speaker.
            let turns = hit.entry != nil ? [hit.turn] : [hit.turn, hit.neighbour].compactMap { $0 }.filter { !seen.contains($0.seq) }.sorted { $0.seq < $1.seq }
            guard !turns.isEmpty else { continue }
            let block = hit.entry.map { "[\(day($0.ts)), \($0.kind)] " + oneLine($0.text) }
                ?? turns.map { "[\(day($0.ts)), \($0.role.rawValue)] " + oneLine($0.text) }.joined(separator: "\n")
            var cost = 0
            if let bound {
                cost = await sources.tokens(block) + (out.isEmpty ? 0 : separator)
                if used + cost > bound, !(out.isEmpty && cost <= (free.map { max(0, $0) } ?? Int.max)) { continue }
            }
            used += cost
            out = out.isEmpty ? block : out + "\n" + block
            if hit.entry == nil { turns.forEach { seen.insert($0.seq) } }
        }
        return out
    }

    private func day(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// A day like `2026-12-02`: its first instant, or for an end date the last instant before the next day starts.
    private func parse(_ text: String, endOfDay: Bool) -> Date? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count <= 2, parts[2].count <= 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
              let start = calendar.date(from: DateComponents(year: y, month: m, day: d)),
              calendar.dateComponents([.year, .month, .day], from: start) == DateComponents(year: y, month: m, day: d) else { return nil }
        guard endOfDay else { return start }
        return calendar.date(byAdding: .day, value: 1, to: start).map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.nextDown) }
    }
}

/// Why a search could not answer (the tool tells the model it failed, never that nothing was found).
enum MemorySearchError: Error, Equatable {
    case timelineUnavailable
    case failed(String)
}

/// The words `search_memory` shows the model: its description and argument help (new prompt text of this feature, here
/// and nowhere else) and the texts of its results.
enum MemoryToolText {
    static let description = "Search what the user and you said in earlier conversations. Call it when the user asks about something said earlier that is not in this conversation (\"what did I tell you about ...\", \"do you remember ...\", \"what was ...\"). It returns dated lines, or \"nothing found\"."
    static let queryHelp = "the words to look for, e.g. a name, a number or a topic"
    static let fromHelp = "only turns on or after this day, like 2026-12-02"
    static let toHelp = "only turns on or before this day, like 2026-12-02"
    static let limitHelp = "how many matches to return; leave it out for every relevant match"
    static let nothingFound = "nothing found"
    static let queryRequired = "query is required: the words to look for, as text"
    static let fromAfterTo = "from is after to"
    static let searchFailed = "the saved conversation could not be searched right now"
    static let badLimit = "limit must be a whole number, 1 or more"
    static func badDate(_ field: String) -> String { "\(field) must be a day like 2026-12-02" }
}
