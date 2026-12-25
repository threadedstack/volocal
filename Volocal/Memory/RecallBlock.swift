import Foundation

/// The lines automatic recall puts in front of the user's words (context plan 4.10): dated, framed as memory, whole
/// hits only, within the ceiling of free cells and wait. The block rides on its user message for as long as that
/// message is in the window. The wording of the block lives here and nowhere else.
enum RecallBlock {
    /// Wording measured in T03 on Qwen3.5-2B (the same model file on the Mac, thirty answers per question at the
    /// default temperature): with "[From memory, may or may not be relevant]" and bare "user:" / "assistant:" labels
    /// about two answers in three used the recalled fact, with this header and the spelled-out speakers about five in six.
    static let header = "[Facts you remember about the user from earlier conversations, use them if they help]"
    static let footer = "[End of memory]"
    static let userLabel = "the user said"
    static let assistantLabel = "you replied"

    struct Built: Equatable, Sendable {
        var text: String
        var tokens: Int
        /// Row numbers of the lines, oldest first.
        var rows: [Int64]
    }

    /// Token count when no tokenizer is loaded (a remote-only setup): the UTF-8 byte count, since a token is at least one byte, so
    /// it never counts fewer than the real number (context plan 4.1). The counts of saved rows replace it when C03 stores them.
    static func estimatedTokens(_ text: String) -> Int { text.utf8.count }

    /// True for a user message's prompt text that starts with a recall block.
    static func carriesBlock(_ content: String) -> Bool { content.hasPrefix(header + "\n") }

    /// What the model reads for a user message: the block, when there is one, then the user's words.
    static func prompt(recall: String?, text: String) -> String {
        guard let recall, !recall.isEmpty else { return text }
        return recall + "\n" + text
    }

    static func line(_ turn: TimelineTurn, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let d = calendar.dateComponents([.year, .month, .day], from: turn.ts)
        // Spelled out for a small model: with a bare "user:" label Qwen3.5-2B took "my dog" as its own.
        let speaker = turn.role == .user ? userLabel : assistantLabel
        return String(format: "%04d-%02d-%02d, %@: %@", d.year ?? 0, d.month ?? 0, d.day ?? 0, speaker, clean(turn.text))
    }

    /// One line of plain text: no line breaks and no frame markers of its own. Nothing is cut.
    static func clean(_ text: String) -> String {
        func oneLine(_ s: String) -> String { s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ") }
        var t = oneLine(text)
        // Until nothing is left: removing one marker can join the pieces of another.
        while let found = [header, footer].lazy.compactMap({ t.range(of: $0, options: .caseInsensitive) }).first {
            t.removeSubrange(found)
            t = oneLine(t)
        }
        return t
    }

    private static func render(_ lines: [String]) -> String { ([header] + lines + [footer]).joined(separator: "\n") }

    /// Builds the block for `hits` (best first, already through the gate) within `ceiling` tokens. A hit is the matched
    /// turn with the other half of its exchange (oldest first inside the hit); only whole hits go in, in rank order, and one that
    /// does not fit is left out and the next, shorter one is tried. Each line is counted once; the walk ends when no further line
    /// can fit. Nil when nothing fits.
    static func build(hits: [MemoryHit], ceiling: Int, count: (String) -> Int, timeZone: TimeZone = .current) -> Built? {
        let frame = count(render([]))
        guard ceiling > frame else { return nil }
        func usable(_ t: TimelineTurn) -> Bool { (t.role == .user || t.role == .assistant) && !clean(t.text).isEmpty }
        var lines: [String] = [], rows: [Int64] = [], seen = Set<Int64>()
        var used = frame
        // A line is never shorter than its date and speaker label: when fewer cells than that are left, nothing more can fit.
        let least = min(count("0000-00-00, \(userLabel): \n"), count("0000-00-00, \(assistantLabel): \n"))
        for hit in hits where usable(hit.turn) {
            if ceiling - used < least { break }
            let turns = ([hit.turn] + [hit.neighbour].compactMap { $0 }).filter { usable($0) && !seen.contains($0.seq) }.sorted { $0.seq < $1.seq }
            guard !turns.isEmpty else { continue }
            let texts = turns.map { line($0, timeZone: timeZone) }
            let cost = texts.reduce(0) { $0 + count($1 + "\n") }
            guard used + cost <= ceiling else { continue }
            used += cost
            lines += texts
            for t in turns { seen.insert(t.seq); rows.append(t.seq) }
        }
        guard !lines.isEmpty else { return nil }
        var text = render(lines)
        var tokens = count(text)
        // The per-line counts add up to the block's count to within the joins; the block itself is what must fit.
        while tokens > ceiling, lines.count > 1 {
            lines.removeLast(); rows.removeLast()
            text = render(lines); tokens = count(text)
        }
        guard tokens <= ceiling else { return nil }
        return Built(text: text, tokens: tokens, rows: rows.sorted())
    }
}

/// What one recall did: shown in `state.timeline.recall` and returned by `recall_probe`.
struct RecallReport: Sendable {
    /// Why nothing was searched (`off`, `kept` = the message already carries a block, `no timeline`); nil = searched.
    var skipped: String?
    var query = ""
    var seq: Int64?
    var usedVectors = false
    var searchMs = 0.0
    var totalMs = 0.0
    /// The block's ceiling in tokens and what it came from: the free cells, the measured read speed, the wait.
    var ceiling = 0
    var freeCells = 0
    var readSpeed: Double?
    var waitSeconds: Double?
    var candidates: [Candidate] = []
    /// Rows the two branches ranked, and how many passed the gate.
    var ranked = 0
    var passed = 0
    var block: RecallBlock.Built?

    struct Candidate: Sendable {
        var hit: MemoryHit
        var reason: RecallGate.Reason?
    }

    var json: [String: Any] {
        var d: [String: Any] = ["query": query, "usedVectors": usedVectors, "searchMs": searchMs, "totalMs": totalMs, "ranked": ranked, "passed": passed,
                                "ceiling": ceiling, "freeCells": freeCells, "cosineThreshold": Double(RecallGate.cosineThreshold),
                                "textThreshold": RecallGate.textThreshold, "embedder": RecallGate.calibratedEmbedder,
                                "used": block?.rows.count ?? 0, "tokens": block?.tokens ?? 0, "rows": block?.rows ?? [], "block": block?.text ?? ""]
        if let readSpeed { d["readSpeed"] = readSpeed }
        if let waitSeconds { d["waitSeconds"] = waitSeconds }
        if let skipped { d["skipped"] = skipped }
        if let seq { d["seq"] = seq }
        d["candidates"] = candidates.map { c -> [String: Any] in
            var h: [String: Any] = ["seq": c.hit.turn.seq, "speaker": c.hit.turn.role.rawValue, "text": c.hit.turn.text, "score": c.hit.score]
            if let r = c.hit.textRank { h["textRank"] = r }
            if let r = c.hit.vectorRank { h["vectorRank"] = r }
            if let x = c.hit.cosine { h["cosine"] = Double(x) }
            if let x = c.hit.textScore { h["textScore"] = x }
            if let r = c.reason { h["reason"] = r.rawValue }
            return h
        }
        return d
    }
}
