import Foundation

/// The memory block of a prompt (context plan 4.2): the one place of its wording. Facts, then the summaries that cover the time before the
/// first verbatim exchange, each stretch of time at its highest finished level, printed oldest first with dates. The entries and facts are read
/// from the timeline store and rendered whole; only when the prompt would not fit the window is the block cut, oldest summaries and notes
/// first, then oldest facts (`fitting`). There is no share and no cap.
///
/// ```
/// Earlier:
/// [2026-12-01] note
/// [2026-12-02 to 2026-12-14] summary
///
/// Known facts:
/// - fact
/// ```
struct MemoryBlock: Equatable, Sendable {
    /// The two header lines of the block. New prompt text, written here and nowhere else (pinned by `VolocalTests/Resources/memory-block.txt`).
    static let earlierHeader = "Earlier:"
    static let factsHeader = "Known facts:"

    /// Entries and facts the block shows, oldest first.
    var entries: [MemoryEntry] = []
    var facts: [MemoryFact] = []
    /// What the block would show with nothing cut, and what the cut left out (still stored and found by search, 4.9).
    var cutEntries = 0
    var cutFacts = 0
    var timeZone: TimeZone = .current

    static let empty = MemoryBlock()

    var isEmpty: Bool { entries.isEmpty && facts.isEmpty }
    var text: String { Self.render(entries: entries, facts: facts, timeZone: timeZone) }
    /// What follows the rules in the system block (with its separator), or "" when there is nothing to show.
    var part: String { isEmpty ? "" : PromptComposer.separator + text }

    /// The rows the block shows, which search leaves out (4.9): every shown entry's span, and the source row of every shown fact.
    var spans: [ClosedRange<Int64>] {
        entries.map { $0.firstSeq...$0.lastSeq } + facts.map { $0.sourceSeq...$0.sourceSeq }
    }

    // MARK: Rendering

    static func render(entries: [MemoryEntry], facts: [MemoryFact], timeZone: TimeZone = .current) -> String {
        let earlier = entries.isEmpty ? "" : ([earlierHeader] + entries.map { line($0, timeZone: timeZone) }).joined(separator: "\n")
        let known = facts.isEmpty ? "" : ([factsHeader] + facts.map { "- \($0.text)" }).joined(separator: "\n")
        return [earlier, known].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// `[2026-12-01] text`, or `[2026-12-01 to 2026-12-14] text` for a span over more than one day.
    static func line(_ e: MemoryEntry, timeZone: TimeZone) -> String {
        let from = day(e.startTs, timeZone), to = day(e.endTs, timeZone)
        return from == to ? "[\(from)] \(oneLine(e.text))" : "[\(from) to \(to)] \(oneLine(e.text))"
    }

    private static func oneLine(_ s: String) -> String {
        s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func day(_ d: Date, _ tz: TimeZone) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let p = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0)
    }

    // MARK: The cut

    /// The block for `entries` and `facts` (oldest first) as it fits `allowed`, the most the prompt can give it: `cost` is what a block text
    /// takes in the prompt (tokens). Whole when it fits. Otherwise the oldest entries go first (the fewest that make it fit), then the
    /// oldest facts. `allowed` of zero or less shows nothing.
    static func fitting(entries: [MemoryEntry], facts: [MemoryFact], allowed: Int, timeZone: TimeZone = .current, cost: (String) -> Int) -> MemoryBlock {
        func make(_ dropEntries: Int, _ dropFacts: Int) -> MemoryBlock {
            MemoryBlock(entries: Array(entries.dropFirst(dropEntries)), facts: Array(facts.dropFirst(dropFacts)),
                        cutEntries: dropEntries, cutFacts: dropFacts, timeZone: timeZone)
        }
        func fits(_ b: MemoryBlock) -> Bool { b.isEmpty || cost(b.text) <= allowed }
        guard allowed > 0 else { return make(entries.count, facts.count) }
        if fits(make(0, 0)) { return make(0, 0) }
        // The cost only falls as entries (then facts) go, so the fewest that fit is found by bisection.
        if fits(make(entries.count, 0)) {
            var lo = 1, hi = entries.count   // lo: known not to fit when `lo - 1` are dropped
            while lo < hi { let mid = (lo + hi) / 2; if fits(make(mid, 0)) { hi = mid } else { lo = mid + 1 } }
            return make(lo, 0)
        }
        var lo = 1, hi = facts.count
        while lo < hi { let mid = (lo + hi) / 2; if fits(make(entries.count, mid)) { hi = mid } else { lo = mid + 1 } }
        return make(entries.count, lo)
    }

    /// The block text (with or without its separator) without its oldest line: the first entry line of "Earlier:", else the first fact line.
    /// A header whose lines are all gone goes with them. nil when nothing is left to drop. The prompt fitter's last resort (4.2).
    static func droppingOldestLine(of part: String) -> String? {
        guard !part.isEmpty else { return nil }
        let lead = part.hasPrefix(PromptComposer.separator) ? PromptComposer.separator : ""
        var lines = String(part.dropFirst(lead.count)).components(separatedBy: "\n")
        func isHeader(_ l: String) -> Bool { l == earlierHeader || l == factsHeader }
        guard let i = lines.firstIndex(where: { !isHeader($0) && !$0.isEmpty }) else { return nil }
        lines.remove(at: i)
        // A header with nothing under it goes, and the blank line before the next section with it.
        var out: [String] = []
        for (k, l) in lines.enumerated() {
            if isHeader(l), k + 1 >= lines.count || lines[k + 1].isEmpty || isHeader(lines[k + 1]) { continue }
            out.append(l)
        }
        let text = out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "" : lead + text
    }
}
