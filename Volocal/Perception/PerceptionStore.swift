import Foundation

private let logger = VLog.logger("perception")

/// What the phone has noticed and done in perception mode (spec section K), the one store every sense writes into and the loop reads from:
/// the current reading of each sense, the overheard log, the last camera glance, the companion's own unprompted acts with their outcomes, and the
/// agenda the reflection step writes. Persisted as one JSON file so a relaunch keeps the agenda, the acts and the last readings. The store
/// holds data; it does not decide anything (the loop and the senses do).
@MainActor
final class PerceptionStore: ObservableObject {
    struct Reading: Codable, Equatable, Sendable {
        var text: String
        var at: Date
    }
    struct Overheard: Codable, Equatable, Sendable {
        var time: Date
        var speaker: String
        var text: String
    }
    struct Glance: Codable, Equatable, Sendable {
        var time: Date
        var text: String
    }
    struct Act: Codable, Equatable, Sendable, Identifiable {
        enum Kind: Codable, Equatable, Sendable {
            case said(String), face(String), looked, noted(String)
        }
        var id: UUID = UUID()
        var time: Date
        var kind: Kind
        var outcome: SituationReport.Act.Outcome = .pending
    }
    struct AgendaItem: Codable, Equatable, Sendable {
        var what: String
        var when: String
        var why: String
    }
    struct Snapshot: Codable, Equatable, Sendable {
        /// The current reading of each sense by its fixed word (`SituationReport.Sense.name`).
        var readings: [String: Reading] = [:]
        var overheard: [Overheard] = []
        var glance: Glance?
        var acts: [Act] = []
        var agenda: [AgendaItem] = []
        /// What the reflection step was curious about, kept for the next reflection and the harness; not shown in a report.
        var questions: [String] = []
        /// When the last report was built (the overheard log of the next one starts here).
        var lastReport: Date?
        /// When the reflection step last ran (its next input starts here).
        var lastReflection: Date?
    }

    @Published private(set) var snapshot = Snapshot()
    private let fileURL: URL
    /// The order of the senses in a report: the order they are listed in the spec's senses table.
    static let senseOrder = ["location", "calendar", "motion", "phone", "network", "audio", "sound", "weather", "health", "focus", "playing", "photos"]

    static let shared = PerceptionStore()

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("perception.json")
        load()
    }

    // MARK: Writes (each sense, the loop, reflection)

    /// A sense's current reading; an unchanged text keeps its time (the report shows states, not repeats).
    func observe(_ sense: String, _ text: String, at: Date = Date()) {
        if snapshot.readings[sense]?.text == text { return }
        snapshot.readings[sense] = Reading(text: text, at: at); save()
    }
    func clear(sense: String) { if snapshot.readings.removeValue(forKey: sense) != nil { save() } }
    func overheard(_ text: String, speaker: String, at: Date = Date()) {
        snapshot.overheard.append(Overheard(time: at, speaker: speaker, text: text)); save()
    }
    func glanced(_ text: String, at: Date = Date()) { snapshot.glance = Glance(time: at, text: text); save() }
    /// Records an unprompted act, outcome pending, and returns it.
    @discardableResult func acted(_ kind: Act.Kind, at: Date = Date()) -> Act {
        let a = Act(time: at, kind: kind); snapshot.acts.append(a); save(); return a
    }
    /// Settles every pending act (the user answered, or did not, or said stop).
    func settlePendingActs(_ outcome: SituationReport.Act.Outcome) {
        var changed = false
        for i in snapshot.acts.indices where snapshot.acts[i].outcome == .pending { snapshot.acts[i].outcome = outcome; changed = true }
        if changed { save() }
    }
    /// The reflection step's answer: the agenda is replaced whole, the questions kept.
    func reflected(_ out: ReflectionPrompt.Output, at: Date = Date()) {
        snapshot.agenda = out.intentions.map { AgendaItem(what: $0.what, when: $0.when, why: $0.why) }
        snapshot.questions = out.questions
        snapshot.lastReflection = at
        save()
        prune(now: at)
    }
    func reportBuilt(at: Date, timeZone: TimeZone = .current) { snapshot.lastReport = at; save(); prune(now: at, timeZone: timeZone) }
    /// A fresh install's state (the harness `phone_reset`).
    func reset() { snapshot = Snapshot(); save() }

    // MARK: Reads

    /// The report for `now`: the overheard lines since the last report, the readings in the spec's order (unknown senses after them, by name),
    /// the agenda, and the acts of the last `actWindow` (the companion's "recent" acts: the ones a person would still remember, the current day's).
    func report(now: Date, lastExchange: Date?, timeZone: TimeZone = .current) -> SituationReport {
        let since = snapshot.lastReport ?? .distantPast
        let order = Self.senseOrder
        let senses = snapshot.readings.sorted { a, b in
            let ia = order.firstIndex(of: a.key) ?? order.count, ib = order.firstIndex(of: b.key) ?? order.count
            return ia != ib ? ia < ib : a.key < b.key
        }.map { SituationReport.Sense(name: $0.key, text: $0.value.text) }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = timeZone
        let dayStart = cal.startOfDay(for: now)
        return SituationReport(
            now: now, lastExchange: lastExchange,
            overheard: snapshot.overheard.filter { $0.time > since }.map { .init(time: $0.time, speaker: $0.speaker, text: $0.text) },
            glance: snapshot.glance.map { .init(time: $0.time, text: $0.text) },
            senses: senses,
            agenda: snapshot.agenda.map { .init(what: $0.what, when: $0.when) },
            acts: snapshot.acts.filter { $0.time >= dayStart }.map { .init(time: $0.time, kind: Self.reportKind($0.kind), outcome: $0.outcome) },
            timeZone: timeZone)
    }

    /// The companion's own acts since `since` as reflection events (the exchanges come from the timeline).
    func actEvents(since: Date) -> [ReflectionPrompt.Event] {
        snapshot.acts.filter { $0.time > since }.map { .act($0.time, Self.reportKind($0.kind), $0.outcome) }
    }
    /// The overheard lines since `since` as reflection events.
    func overheardEvents(since: Date) -> [ReflectionPrompt.Event] {
        snapshot.overheard.filter { $0.time > since }.map { .overheard($0.time, speaker: $0.speaker, $0.text) }
    }
    var agendaItems: [SituationReport.AgendaItem] { snapshot.agenda.map { .init(what: $0.what, when: $0.when) } }

    static func reportKind(_ k: Act.Kind) -> SituationReport.Act.Kind {
        switch k {
        case .said(let s): return .said(s)
        case .face(let m): return .face(m)
        case .looked: return .looked
        case .noted(let s): return .noted(s)
        }
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        do { snapshot = try JSONDecoder().decode(Snapshot.self, from: data) }
        catch { logger.error("[perception] store unreadable, starting empty: \(error.localizedDescription)") }
    }
    /// What no read can reach any more goes: overheard lines and acts before both the last report and the last reflection (the report reads
    /// since the last report, the reflection since the last reflection), acts also only once they are before the current day (the report
    /// shows the day's acts).
    func prune(now: Date = Date(), timeZone: TimeZone = .current) {
        let readPoint = min(snapshot.lastReport ?? .distantPast, snapshot.lastReflection ?? .distantPast)
        var cal = Calendar(identifier: .gregorian); cal.timeZone = timeZone
        let dayStart = cal.startOfDay(for: now)
        let before = (snapshot.overheard.count, snapshot.acts.count)
        snapshot.overheard.removeAll { $0.time <= readPoint }
        snapshot.acts.removeAll { $0.time <= readPoint && $0.time < dayStart }
        if before != (snapshot.overheard.count, snapshot.acts.count) { save() }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
        } catch { logger.error("[perception] store write failed: \(error.localizedDescription)") }
    }
}
