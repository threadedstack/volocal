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
    /// Between the block and the question (T03, measured on the remote form and the local form: 0.844 and 0.967 of the answers hold the recalled fact,
    /// against 0.656 and 0.856 without it; `docs/ai/evidence/T03/wording-results.json`). It is part of the block: its tokens are counted with it.
    static let instruction = "Answer the question below from these facts when it is about them."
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
    /// A topic-rules block in front (R01b) counts: the message carries an injected block either way.
    static func carriesBlock(_ content: String) -> Bool { content.hasPrefix(header + "\n") || RulesBlock.carriesTopicBlock(content) }

    /// What the model reads for a user message: the topic rules and the recall block, when there are any, then the user's words.
    static func prompt(recall: String?, rules: String? = nil, text: String) -> String {
        RulesBlock.carrier(rules: rules, recall: recall, text: text)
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
        while let found = [header, footer, instruction].lazy.compactMap({ t.range(of: $0, options: .caseInsensitive) }).first {
            t.removeSubrange(found)
            t = oneLine(t)
        }
        return t
    }

    private static func render(_ lines: [String], answerLine: Bool) -> String {
        ([header] + lines + [footer] + (answerLine ? [instruction] : [])).joined(separator: "\n")
    }

    /// Builds the block for `hits` (best first, already through the gate) within `ceiling` tokens. A hit is the matched
    /// turn with the other half of its exchange (oldest first inside the hit); only whole hits go in, in rank order, and one that
    /// does not fit is left out and the next, shorter one is tried. Each line is counted once; the walk ends when no further line
    /// can fit. Nil when nothing fits. The hits are fitted against the ceiling as the block was before the answer line existed (header, whole hit
    /// lines, footer); the answer line is added only when the block with it still fits, and is the first thing given up: a fact without the line is
    /// used (0.656 of remote answers, 0.856 of local ones) and no block is not (0), and a hit is never dropped to make room for it.
    static func build(hits: [MemoryHit], ceiling: Int, count: (String) -> Int, timeZone: TimeZone = .current) -> Built? {
        let frame = count(render([], answerLine: false))
        guard ceiling > frame else { return nil }
        func usable(_ t: TimelineTurn) -> Bool { (t.role == .user || t.role == .assistant) && !clean(t.text).isEmpty }
        var lines: [String] = [], rows: [Int64] = [], seen = Set<Int64>()
        var used = frame
        // A line is never shorter than its date and speaker label: when fewer cells than that are left, nothing more can fit.
        let least = min(count("0000-00-00, \(userLabel): \n"), count("0000-00-00, \(assistantLabel): \n"))
        for hit in hits where hit.entry == nil && usable(hit.turn) {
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
        var text = render(lines, answerLine: false)
        var tokens = count(text)
        // The per-line counts add up to the block's count to within the joins; the block itself is what must fit.
        while tokens > ceiling, lines.count > 1 {
            lines.removeLast(); rows.removeLast()
            text = render(lines, answerLine: false); tokens = count(text)
        }
        guard tokens <= ceiling else { return nil }
        let withLine = render(lines, answerLine: true), withLineTokens = count(withLine)
        if withLineTokens <= ceiling { text = withLine; tokens = withLineTokens }
        return Built(text: text, tokens: tokens, rows: rows.sorted())
    }
}

/// What one recall did: shown in `state.timeline.recall` and returned by `recall_probe`.
struct RecallReport: Sendable {
    /// Why nothing was searched (`off`, `kept` = the message already carries a block, `no timeline`, `embedder not loaded`, ...); nil = searched.
    var skipped: String?
    var query = ""
    var seq: Int64?
    var searchMs = 0.0
    var totalMs = 0.0
    /// The block's ceiling in tokens and what it came from: the free cells, the measured read speed, the wait.
    var ceiling = 0
    var freeCells = 0
    var readSpeed: Double?
    var waitSeconds: Double?
    /// The gate: rows searched, the gap after the largest drop (nil where the statistic does not exist), the cut, the rows it passed and
    /// the rows only the term-kind rule passed.
    var rowsSearched = 0
    var gap: Double?
    var spread = 0.0
    var undefined: String?
    var cut = 0.0
    var gapRows: [Int64] = []
    var termRows: [Int64] = []
    /// The best rows by corrected score (probe only).
    var top: [[String: Any]] = []
    var passed = 0
    var block: RecallBlock.Built?
    /// The topic rules of the turn (context plan 4.13): the rule ids that passed the gate, in list order, the gap over the phrases (nil where
    /// it does not exist), and the block of those that fit (they take the ceiling before the recall block).
    var topicMatched: [String] = []
    var topicGap: Double?
    var rules: RulesBlock.TopicBuilt?

    var json: [String: Any] {
        var d: [String: Any] = ["query": query, "searchMs": searchMs, "totalMs": totalMs, "rowsSearched": rowsSearched, "passed": passed, "cut": cut,
                                "ceiling": ceiling, "freeCells": freeCells, "gapRows": gapRows, "termRows": termRows, "spread": spread, "embedder": RecallCalibration.shipped?.embedder.id ?? "",
                                "topicMatched": topicMatched, "rulesUsed": rules?.rules.count ?? 0, "rulesTokens": rules?.tokens ?? 0, "rulesBlock": rules?.text ?? "",
                                "used": block?.rows.count ?? 0, "tokens": block?.tokens ?? 0, "rows": block?.rows ?? [], "block": block?.text ?? "", "top": top]
        if let gap { d["gap"] = gap }
        if let topicGap { d["topicGap"] = topicGap }
        if let undefined { d["undefined"] = undefined }
        if let readSpeed { d["readSpeed"] = readSpeed }
        if let waitSeconds { d["waitSeconds"] = waitSeconds }
        if let skipped { d["skipped"] = skipped }
        if let seq { d["seq"] = seq }
        return d
    }
}
