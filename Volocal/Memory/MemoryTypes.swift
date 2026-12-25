import Foundation

/// A note or a summary (context plan 4.2): a span of turns, `firstSeq...lastSeq`, written once and never rewritten.
/// Stored in the `summaries` table.
struct MemoryEntry: Equatable, Sendable, Identifiable {
    enum Level: Int, Comparable, Sendable {
        /// One or two sentences over a run of whole exchanges, written directly from raw turns.
        case note = 1
        /// Level 2, scheduled compaction (4.3).
        case day = 2
        /// Level 3, scheduled compaction (4.3).
        case period = 3
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    var id: UUID
    var level: Level
    var startTs: Date
    var endTs: Date
    var firstSeq: Int64
    var lastSeq: Int64
    var text: String
    /// The model that wrote it.
    var model: String?
    /// What it was written from: 0 = raw turns, otherwise the level of the entries folded.
    var sourceLevel = 0

    func overlaps(_ other: MemoryEntry) -> Bool { firstSeq <= other.lastSeq && other.firstSeq <= lastSeq }
}

/// One short verbatim line about the user (a name, a number, a preference, a plan) with the turn it came from.
/// Code de-duplicates facts; the model never rewrites them.
struct MemoryFact: Equatable, Sendable, Identifiable {
    var id: UUID
    var text: String
    var sourceSeq: Int64
    var ts: Date

    /// The de-duplication key: case, accents, punctuation and spacing do not make a new fact.
    static func key(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let words = folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return words.joined(separator: " ")
    }
}
