import Foundation

/// What the prompt carries of the saved history besides the live window (context plan 4.2): a pure function of the timeline's entries and
/// facts, the first verbatim exchange and the budget. A note and the turns it covers are never in the prompt together.
enum ContextAssembler {
    /// The entries the block may show for a first verbatim exchange at row `seq`, oldest first. An entry is used only when its `last_seq` is
    /// below `seq`; one that reaches into the verbatim exchanges is skipped and the time before the cut is shown from the entries of the next
    /// lower level that end before it. Each stretch of time is shown at its highest finished level (period, else day, else note), so no row is
    /// summarised twice.
    static func usableEntries(_ entries: [MemoryEntry], firstVerbatimSeq seq: Int64) -> [MemoryEntry] {
        var chosen: [MemoryEntry] = []
        for e in entries.filter({ $0.lastSeq < seq }).sorted(by: { ($0.level, $1.firstSeq) > ($1.level, $0.firstSeq) }) where !chosen.contains(where: { $0.overlaps(e) }) {
            chosen.append(e)
        }
        return chosen.sorted { ($0.firstSeq, $0.level) < ($1.firstSeq, $1.level) }
    }

    /// The facts of rows before the first verbatim exchange: a fact said in a verbatim exchange is in the prompt already.
    static func usableFacts(_ facts: [MemoryFact], firstVerbatimSeq seq: Int64) -> [MemoryFact] {
        facts.filter { $0.sourceSeq < seq }.sorted { ($0.ts, $0.sourceSeq) < ($1.ts, $1.sourceSeq) }
    }

    /// The block for a first verbatim exchange at row `seq`: what the rule selects, cut only to `allowed` (4.2).
    static func block(entries: [MemoryEntry], facts: [MemoryFact], firstVerbatimSeq seq: Int64, allowed: Int,
                      timeZone: TimeZone = .current, cost: (String) -> Int) -> MemoryBlock {
        MemoryBlock.fitting(entries: usableEntries(entries, firstVerbatimSeq: seq), facts: usableFacts(facts, firstVerbatimSeq: seq),
                            allowed: allowed, timeZone: timeZone, cost: cost)
    }

    /// The last row an entry represents: every exchange whose last message is at or below it has its note (notes are written in order, so
    /// they form a prefix of the timeline). 0 when there is none.
    static func coveredThrough(_ entries: [MemoryEntry]) -> Int64 { entries.map(\.lastSeq).max() ?? 0 }

    /// The exchanges of a window that a note covers, from the front: `lastSeqs[i]` is the row of the last message of exchange `i` (nil when it
    /// has no row). Leading exchanges only; the first uncovered one ends the count.
    static func coveredExchanges(lastSeqs: [Int64?], coveredThrough: Int64) -> Int {
        var n = 0
        for s in lastSeqs { guard let s, s <= coveredThrough else { break }; n += 1 }
        return n
    }

    /// The window start that settles with the memory block it brings (4.1: `H` takes `mem` out, and `mem` depends on where the window starts).
    /// `start(mem)` is the window start for a memory block of `mem` tokens; `memory(start)` the block's tokens when the window starts there.
    /// The start only moves later (a later start gives the block more entries, never fewer), so this ends after at most `limit` passes.
    static func settle(initial: Int, limit: Int, start: (Int) -> Int, memory: (Int) -> Int) -> (start: Int, memory: Int) {
        var mem = initial
        var s = start(mem)
        for _ in 0..<max(1, limit) {
            let m = memory(s)
            let next = max(s, start(m))
            mem = m
            if next == s { return (s, mem) }
            s = next
        }
        return (s, memory(s))
    }
}
