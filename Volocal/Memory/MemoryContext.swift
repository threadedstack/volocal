import Foundation

/// What the prompt can carry of the saved history (context plan 4.2), read from the timeline store and kept in memory so that building a
/// prompt reads no database: the notes, summaries and facts, and a counter that changes whenever they do. Written to by the note job (and the
/// scheduled summaries of T05) through `refresh()`.
@MainActor
final class MemoryContext {
    private let store: TimelineStore?
    private(set) var entries: [MemoryEntry] = []
    private(set) var facts: [MemoryFact] = []
    /// Changes whenever the notes, summaries or facts do.
    private(set) var version = 0
    /// Auto-compact (4.7) for the model in use: off = the prompt carries no memory block and no step moves its window.
    var autoCompact: () -> Bool = { true }

    init(store: TimelineStore?) { self.store = store }

    /// Reads the notes, summaries and facts again.
    func refresh() async {
        guard let store else { return }
        let e = (try? await store.entries()) ?? entries
        let f = (try? await store.facts()) ?? facts
        guard e != entries || f != facts else { return }
        entries = e; facts = f
        version += 1
    }

    /// Replaces what is held (tests, harness).
    func set(entries e: [MemoryEntry], facts f: [MemoryFact]) { entries = e; facts = f; version += 1 }

    var enabled: Bool { autoCompact() }
    /// The last row a note covers (4.4: exchanges at or below it have their note).
    var coveredThrough: Int64 { ContextAssembler.coveredThrough(entries) }
}

/// What a prompt carries of it: the block, its size, and the row of the first exchange the window carries verbatim, which the block was
/// built for. The prompt keeps the part it was built with until a step, a loss of the cells or another first exchange changes it, so the bytes
/// in front of the window stay the same from turn to turn (4.4).
struct MemoryPart: Equatable, Sendable {
    var firstVerbatimSeq: Int64?
    var block: MemoryBlock
    /// What the block takes in the system block, measured (the tokens of the system block with it less without).
    var tokens: Int

    static let empty = MemoryPart(firstVerbatimSeq: nil, block: .empty, tokens: 0)
}

/// What search leaves out because the prompt already shows it (4.9): the rows of the live window and the spans of every entry and fact the block
/// shows, and the ids of the entries and facts themselves. An entry inside the span of a shown entry is shown as that entry.
struct MemoryShown: Equatable, Sendable {
    var ranges: [ClosedRange<Int64>] = []
    var ids: Set<UUID> = []
    var entrySpans: [ClosedRange<Int64>] = []

    init() {}
    init(parts: [MemoryPart]) {
        for p in parts {
            ranges += p.block.spans
            ids.formUnion(p.block.entries.map(\.id)); ids.formUnion(p.block.facts.map(\.id))
            entrySpans += p.block.entries.map { $0.firstSeq...$0.lastSeq }
        }
    }

    /// Whether a note, summary or fact with this id and span is in the prompt as it is or inside a shown entry.
    func hides(id: UUID, first: Int64, last: Int64, isFact: Bool) -> Bool {
        if ids.contains(id) { return true }
        return !isFact && entrySpans.contains { $0.lowerBound <= first && last <= $0.upperBound }
    }
}
