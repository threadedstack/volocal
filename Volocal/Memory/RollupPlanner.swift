import Foundation

/// How long a stretch the period summaries (level 3) cover, counted from the first saved turn (context plan 4.3, 4.7).
enum RollupPeriod: String, Codable, CaseIterable, Sendable {
    case twoWeeks = "2weeks"
    case month = "1month"

    /// The label of the setting.
    var label: String { self == .twoWeeks ? "2 weeks" : "1 month" }

    /// The start of period `k`: `k` periods after the first day. A period is two calendar weeks or one calendar month.
    func boundary(_ k: Int, from first: Date, calendar: Calendar) -> Date {
        let start = calendar.startOfDay(for: first)
        switch self {
        case .twoWeeks: return calendar.date(byAdding: .day, value: 14 * k, to: start) ?? start
        case .month: return calendar.date(byAdding: .month, value: k, to: start) ?? start
        }
    }

    /// The period that holds `date` (0 is the one that starts with the first day).
    func index(of date: Date, from first: Date, calendar: Calendar) -> Int {
        let start = calendar.startOfDay(for: first)
        guard date > start else { return 0 }
        let unit: Calendar.Component = self == .twoWeeks ? .day : .month
        let span = calendar.dateComponents([unit], from: start, to: date).value(for: unit) ?? 0
        var k = max(0, self == .twoWeeks ? span / 14 : span)
        while boundary(k + 1, from: first, calendar: calendar) <= date { k += 1 }
        while k > 0, boundary(k, from: first, calendar: calendar) > date { k -= 1 }
        return k
    }
}

/// A day or period that is due for its summary (4.3): the notes to fold, oldest first.
struct RollupDue: Equatable, Sendable {
    var level: MemoryEntry.Level
    var notes: [MemoryEntry]
    /// The day is not over: the oldest notes of the current day, folded early because the notes would leave the next exchange without room.
    var early = false
    /// When the stretch ended (the moment it fell due); the catch-up order.
    var end: Date

    var firstSeq: Int64 { notes.first?.firstSeq ?? 0 }
    var lastSeq: Int64 { notes.last?.lastSeq ?? 0 }
    /// Names this due in the job's records.
    var key: String { "\(level.rawValue):\(firstSeq)" }
}

/// Which spans are due for a day or period summary, and how a span is cut into parts (context plan 4.3). Pure: the job reads the store and the
/// clock and passes them in. Nothing here is a typed-in size: the parts are cut at `c`, and the calendar units are the plan's.
enum RollupPlanner {
    /// Every day and period that is due, oldest first (by the end of the stretch, a day before the period that ends with it), then the early fold of the
    /// current day when the memory block is being cut. `entries` is everything saved; only the notes (level 1) are read as input, and a note
    /// already inside a summary of the level is not folded again.
    /// - firstTurn: the first saved turn, where the periods start.
    /// - unnotedFrom: the date of the first turn that has no note yet (nil: every turn has one). A stretch is due only when none of its turns waits.
    /// - verbatimSeq: the row of the first exchange the prompt carries verbatim when the block of the prompt in use had to cut entries for room, else nil.
    static func due(entries: [MemoryEntry], firstTurn: Date?, unnotedFrom: Date?, now: Date, period: RollupPeriod,
                    calendar: Calendar, verbatimSeq: Int64?) -> [RollupDue] {
        let notes = entries.filter { $0.level == .note }.sorted { $0.firstSeq < $1.firstSeq }
        let days = entries.filter { $0.level == .day }
        let periods = entries.filter { $0.level == .period }
        func under(_ list: [MemoryEntry], _ n: MemoryEntry) -> Bool { list.contains { $0.overlaps(n) } }
        func ready(_ end: Date) -> Bool { end <= now && (unnotedFrom.map { $0 >= end } ?? true) }
        var out: [RollupDue] = []

        // Finished days: the notes of the day not yet under a day summary (by the day each note began).
        var byDay: [Date: [MemoryEntry]] = [:]
        for n in notes where !under(days, n) { byDay[calendar.startOfDay(for: n.startTs), default: []].append(n) }
        for (day, list) in byDay {
            guard let end = calendar.date(byAdding: .day, value: 1, to: day), ready(end) else { continue }
            out.append(RollupDue(level: .day, notes: list, end: end))
        }

        // Finished periods: the notes of the period not yet under a period summary.
        if let firstTurn {
            var byPeriod: [Int: [MemoryEntry]] = [:]
            for n in notes where !under(periods, n) { byPeriod[period.index(of: n.startTs, from: firstTurn, calendar: calendar), default: []].append(n) }
            for (k, list) in byPeriod {
                let end = period.boundary(k + 1, from: firstTurn, calendar: calendar)
                guard ready(end) else { continue }
                out.append(RollupDue(level: .period, notes: list, end: end))
            }
        }
        out.sort { ($0.end, $0.level.rawValue, $0.firstSeq) < ($1.end, $1.level.rawValue, $1.firstSeq) }

        // The current day, early: its oldest notes that end before the first verbatim exchange, when the block is being cut. One summary of a single
        // note makes no room, so two notes are the least.
        if let verbatimSeq {
            let today = calendar.startOfDay(for: now)
            let list = notes.filter { !under(days, $0) && calendar.startOfDay(for: $0.startTs) == today && $0.lastSeq < verbatimSeq }
            if list.count >= 2 { out.append(RollupDue(level: .day, notes: list, early: true, end: now)) }
        }
        return out
    }

    /// The first part of `notes` cut at note boundaries: as many whole notes, oldest first, as a source of at most `limit` tokens holds, never fewer
    /// than one (4.3: spans that exceed `c` are cut into consecutive parts, each its own summary).
    static func firstPart(of notes: [MemoryEntry], limit: Int, tokens: (String) -> Int) -> [MemoryEntry] {
        guard let first = notes.first else { return [] }
        var part = [first]
        for n in notes.dropFirst() {
            if tokens(CompactionJob.source(ofNotes: part + [n])) > limit { break }
            part.append(n)
        }
        return part
    }

    /// Every part of `notes`, in order: consecutive, each note in exactly one.
    static func parts(of notes: [MemoryEntry], limit: Int, tokens: (String) -> Int) -> [[MemoryEntry]] {
        var rest = notes[...]
        var out: [[MemoryEntry]] = []
        while !rest.isEmpty {
            let p = firstPart(of: Array(rest), limit: limit, tokens: tokens)
            out.append(p)
            rest = rest.dropFirst(p.count)
        }
        return out
    }
}
