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
        /// When the last report was built (the overheard log of the next one starts here).
        var lastReport: Date?
        /// When the reflection step last ran (its next input starts here).
        var lastReflection: Date?
    }

    @Published private(set) var snapshot = Snapshot()
    /// A sense wrote a reading, an overheard line or a glance: a report is due (the loop sets it).
    var onEvent: (() -> Void)?
    /// When the companion last finished speaking (any reply or proactive line). The senses split an utterance as addressed when this is after
    /// the last report, overheard when not.
    private(set) var lastSpoke: Date?
    func spoke(at: Date = Date()) { lastSpoke = at }
    /// A final transcript is an ordinary user turn (addressed) iff the companion spoke since the last report was built; otherwise it is overheard.
    var isAddressed: Bool {
        guard let spoke = lastSpoke else { return false }
        return spoke > (snapshot.lastReport ?? .distantPast)
    }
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
        snapshot.readings[sense] = Reading(text: text, at: at); save(); onEvent?()
    }
    func clear(sense: String) { if snapshot.readings.removeValue(forKey: sense) != nil { save() } }
    func overheard(_ text: String, speaker: String, at: Date = Date()) {
        snapshot.overheard.append(Overheard(time: at, speaker: speaker, text: text)); save(); onEvent?()
    }
    func glanced(_ text: String, at: Date = Date()) { snapshot.glance = Glance(time: at, text: text); save(); onEvent?() }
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
    /// Puts acts settled for a report that was not sent back to pending (by their times).
    func unsettleActs(at times: [Date]) {
        var changed = false
        for i in snapshot.acts.indices where times.contains(snapshot.acts[i].time) && snapshot.acts[i].outcome == .ignored { snapshot.acts[i].outcome = .pending; changed = true }
        if changed { save() }
    }
    /// The reflection step's answer: the agenda is replaced whole.
    func reflected(_ out: ReflectionPrompt.Output, at: Date = Date(), timeZone: TimeZone = .current) {
        snapshot.agenda = out.intentions.map { AgendaItem(what: $0.what, when: $0.when, why: $0.why) }
        snapshot.lastReflection = at
        prune(now: at, timeZone: timeZone)
        save()
    }
    func reportBuilt(at: Date, timeZone: TimeZone = .current) { snapshot.lastReport = at; prune(now: at, timeZone: timeZone); save() }
    /// A fresh install's state (the harness `phone_reset`).
    func reset() { snapshot = Snapshot(); lastSpoke = nil; save() }

    // MARK: Reads

    /// The report for `now`: the overheard lines since the last report, the readings in the spec's order (unknown senses after them, by name),
    /// the agenda, and the current day's acts (the companion's "recent" acts).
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
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do { snapshot = try JSONDecoder().decode(Snapshot.self, from: try Data(contentsOf: fileURL)) }
        catch { logger.error("[perception] store unreadable, starting empty: \(error.localizedDescription)") }
    }
    /// What no read can reach any more goes. Overheard lines are read since the last report and since the last reflection, so a line at or
    /// before both goes. Acts are read from the start of the current day (the report) and since the last reflection (the reflection), so an
    /// act before the day and at or before the last reflection goes. The callers save.
    private func prune(now: Date, timeZone: TimeZone) {
        let lastReport = snapshot.lastReport ?? .distantPast, lastReflection = snapshot.lastReflection ?? .distantPast
        var cal = Calendar(identifier: .gregorian); cal.timeZone = timeZone
        let dayStart = cal.startOfDay(for: now)
        snapshot.overheard.removeAll { $0.time <= min(lastReport, lastReflection) }
        snapshot.acts.removeAll { $0.time <= lastReflection && $0.time < dayStart }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
        } catch { logger.error("[perception] store write failed: \(error.localizedDescription)") }
    }
}
