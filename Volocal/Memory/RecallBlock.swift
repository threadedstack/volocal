import Foundation

/// The lines automatic recall puts in front of the user's words (context plan 4.10): dated, framed as memory and
/// held to a token cap. The block rides on its user message for as long as that message is in the window.
enum RecallBlock {
    /// Wording measured in T03 on Qwen3.5-2B (the same model file on the Mac, thirty answers per question at the
    /// default temperature): with "[From memory, may or may not be relevant]" and bare "user:" / "assistant:" labels
    /// about two answers in three used the recalled fact, with this header and the spelled-out speakers about five in six.
    static let header = "[Facts you remember about the user from earlier conversations, use them if they help]"
    static let footer = "[End of memory]"
    static let maxHits = 3
    static let maxTokens = 200
    /// One recalled turn is cut to this many characters before the token cap is applied.
    static let maxLineCharacters = 300

    struct Built: Equatable, Sendable {
        var text: String
        var tokens: Int
        /// Row numbers of the lines, oldest first.
        var rows: [Int64]
    }

    /// The most tokens a block may take: 200, and at most a quarter of the history window.
    static func tokenCap(historyWindowTokens: Int) -> Int { min(maxTokens, max(0, historyWindowTokens / 4)) }

    /// Token count for text when no tokenizer is loaded (a remote-only setup): never below the real count for English.
    static func estimatedTokens(_ text: String) -> Int { (text.utf8.count + 2) / 3 }

    /// What the model reads for a user message: the block, when there is one, then the user's words.
    static func prompt(recall: String?, text: String) -> String {
        guard let recall, !recall.isEmpty else { return text }
        return recall + "\n" + text
    }

    static func line(_ turn: TimelineTurn, text: String? = nil, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let d = calendar.dateComponents([.year, .month, .day], from: turn.ts)
        // Spelled out for a small model: with a bare "user:" label Qwen3.5-2B took "my dog" as its own.
        let speaker = turn.role == .user ? "the user said" : "you replied"
        return String(format: "%04d-%02d-%02d, %@: %@", d.year ?? 0, d.month ?? 0, d.day ?? 0, speaker, text ?? clean(turn.text))
    }

    /// One line of plain text: no line breaks, no frame markers of its own, cut at a word.
    static func clean(_ text: String, limit: Int = maxLineCharacters) -> String {
        func oneLine(_ s: String) -> String { s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ") }
        var t = oneLine(text)
        // Until nothing is left: removing one marker can join the pieces of another.
        while let found = [header, footer].lazy.compactMap({ t.range(of: $0, options: .caseInsensitive) }).first {
            t.removeSubrange(found)
            t = oneLine(t)
        }
        return cut(t, to: limit)
    }

    private static func cut(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = text.prefix(limit)
        let end = head.lastIndex(of: " ") ?? head.endIndex
        return String(head[..<end]) + "…"
    }

    private static func render(_ lines: [(seq: Int64, text: String)]) -> String {
        ([header] + lines.sorted { $0.seq < $1.seq }.map(\.text) + [footer]).joined(separator: "\n")
    }

    /// Builds the block for `hits` (best first, already through the gate) within `cap` tokens. The matched turns come
    /// first; the other half of each exchange is added while there is room. A first hit that is too long on its own
    /// is cut to fit. Nil when nothing fits.
    static func build(hits: [MemoryHit], cap: Int, count: (String) -> Int, timeZone: TimeZone = .current) -> Built? {
        var lines: [(seq: Int64, text: String)] = []
        func fits(_ extra: (seq: Int64, text: String)) -> Bool { count(render(lines + [extra])) <= cap }
        func has(_ seq: Int64) -> Bool { lines.contains { $0.seq == seq } }
        func usable(_ t: TimelineTurn) -> Bool { (t.role == .user || t.role == .assistant) && !clean(t.text).isEmpty }

        for hit in hits.prefix(maxHits) where usable(hit.turn) && !has(hit.turn.seq) {
            let entry = (seq: hit.turn.seq, text: line(hit.turn, timeZone: timeZone))
            if fits(entry) {
                lines.append(entry)
            } else if lines.isEmpty {
                var limit = maxLineCharacters / 2
                while limit >= 20 {
                    let shorter = (seq: hit.turn.seq, text: line(hit.turn, text: clean(hit.turn.text, limit: limit), timeZone: timeZone))
                    if fits(shorter) { lines.append(shorter); break }
                    limit /= 2
                }
            }
        }
        guard !lines.isEmpty else { return nil }
        for hit in hits.prefix(maxHits) where has(hit.turn.seq) {
            guard let n = hit.neighbour, usable(n), !has(n.seq) else { continue }
            let entry = (seq: n.seq, text: line(n, timeZone: timeZone))
            if fits(entry) { lines.append(entry) }
        }
        let text = render(lines)
        return Built(text: text, tokens: count(text), rows: lines.map(\.seq).sorted())
    }
}

/// What one recall did: shown in `state.timeline.recall` and returned by `recall_probe`.
struct RecallReport: Sendable {
    /// Why nothing was searched (`off`, `kept` = the message already carries a block, `no timeline`); nil = searched.
    var skipped: String?
    var query = ""
    var seq: Int64?
    var refersBack = false
    var usedVectors = false
    var searchMs = 0.0
    var totalMs = 0.0
    var cap = 0
    var candidates: [Candidate] = []
    var block: RecallBlock.Built?

    struct Candidate: Sendable {
        var hit: MemoryHit
        var reason: RecallGate.Reason?
    }

    var json: [String: Any] {
        var d: [String: Any] = ["query": query, "refersBack": refersBack, "usedVectors": usedVectors, "searchMs": searchMs, "totalMs": totalMs,
                                "cap": cap, "threshold": Double(RecallGate.threshold), "used": block?.rows.count ?? 0, "tokens": block?.tokens ?? 0,
                                "rows": block?.rows ?? [], "block": block?.text ?? ""]
        if let skipped { d["skipped"] = skipped }
        if let seq { d["seq"] = seq }
        d["candidates"] = candidates.map { c -> [String: Any] in
            var h: [String: Any] = ["seq": c.hit.turn.seq, "speaker": c.hit.turn.role.rawValue, "text": c.hit.turn.text, "score": c.hit.score]
            if let r = c.hit.textRank { h["textRank"] = r }
            if let r = c.hit.vectorRank { h["vectorRank"] = r }
            if let x = c.hit.cosine { h["cosine"] = Double(x) }
            if let r = c.reason { h["reason"] = r.rawValue }
            return h
        }
        return d
    }
}
