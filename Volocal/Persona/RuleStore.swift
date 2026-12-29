import Foundation

private let logger = VLog.logger("rules")

/// A custom rule: user-written text, an on/off switch and, for a topic rule, the topic phrase it is tied to (4.13). It is a setting like a
/// persona, not memory.
struct Rule: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var text: String
    var enabled: Bool
    /// nil = an always-rule; a phrase = injected beside the user's message only when the message passes the recall gate against it.
    var topic: String?
    /// A memory-writing rule: given to the note job (and the day and period summary jobs) as what to keep and what to leave out, never to a
    /// turn's prompt. It has no topic.
    var memory: Bool

    init(id: UUID = UUID(), text: String, enabled: Bool = true, topic: String? = nil, memory: Bool = false) {
        self.id = id; self.text = text; self.enabled = enabled; self.memory = memory; self.topic = memory ? nil : topic
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        text = try c.decode(String.self, forKey: .text)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        memory = (try c.decodeIfPresent(Bool.self, forKey: .memory)) ?? false
        topic = memory ? nil : try c.decodeIfPresent(String.self, forKey: .topic)
    }
    enum CodingKeys: String, CodingKey { case id, text, enabled, topic, memory }

    /// An always-rule: on every turn's system prompt (neither a topic rule nor a memory-writing rule).
    var isAlways: Bool { topic == nil && !memory }

    var json: [String: Any] { ["id": id.uuidString, "text": text, "enabled": enabled, "topic": topic ?? NSNull(), "memory": memory] }
}

/// A saved topic phrase: what the search table indexes for a topic rule (`TopicIndex`).
struct TopicPhrase: Equatable, Sendable {
    var id: String
    var phrase: String
}

/// A topic rule that is on, as a turn gets it: its phrase for the gate and its text as the prompt carries it (marker strip applied).
struct TopicRule: Equatable, Sendable {
    var id: String
    var phrase: String
    var text: String
}

enum RuleError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case emptyText
    case duplicateID(String)
    case notFound(String)

    var code: String {
        switch self {
        case .emptyText: return "rule.emptyText"
        case .duplicateID: return "rule.duplicateID"
        case .notFound: return "rule.notFound"
        }
    }
    var description: String {
        switch self {
        case .emptyText: return "\(code): the rule has no text"
        case .duplicateID(let k): return "\(code): a rule with id '\(k)' exists"
        case .notFound(let k): return "\(code): no rule '\(k)'"
        }
    }
    var errorDescription: String? { description }
}

/// The rules the user wrote, in the order they are injected, persisted to `Application Support/rules.json` beside the personas.
/// Reset chat and Erase memory do not touch this file. The always-rules that are on go to the prompt through
/// `LLMManager.setAlwaysRules` after every change; the list order is the order in the prompt.
@MainActor
final class RuleStore: ObservableObject {
    static let shared = RuleStore()
    static let currentVersion = 1

    @Published private(set) var rules: [Rule] = []
    private(set) var recoveredFromCorruption = false
    private(set) var lastSaveError: String?

    let fileURL: URL
    /// The prompt the always-rules are installed on; setting it installs the current ones.
    weak var llm: LLMManager? { didSet { push() } }

    nonisolated static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("rules.json")
    }

    init(fileURL: URL = RuleStore.defaultFileURL) {
        self.fileURL = fileURL
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        load()
    }

    // MARK: Lookup

    func rule(id: UUID) -> Rule? { rules.first { $0.id == id } }

    /// Resolves a harness key: a UUID string or a 1-based position in the list.
    func resolve(_ key: String) throws -> Rule {
        if let u = UUID(uuidString: key), let r = rule(id: u) { return r }
        if let i = Int(key), rules.indices.contains(i - 1) { return rules[i - 1] }
        throw RuleError.notFound(key)
    }

    /// The rules that are on, in list order, as the prompt gets them: marker strip applied, rules left empty by it dropped.
    var alwaysTexts: [String] {
        rules.filter { $0.enabled && $0.isAlways }.map { PromptComposer.sanitizePersona($0.text) }.filter { !$0.isEmpty }
    }

    /// The memory-writing rules that are on, in list order, as the note prompt gets them (marker strip applied, rules left empty by it dropped).
    var memoryTexts: [String] {
        rules.filter { $0.enabled && $0.memory }.map { PromptComposer.sanitizePersona($0.text) }.filter { !$0.isEmpty }
    }

    /// The topic rules that are on, in list order. A rule the marker strip leaves empty is dropped, as for the always-rules.
    var topicRules: [TopicRule] {
        rules.compactMap { r in
            guard r.enabled, !r.memory, let phrase = r.topic else { return nil }
            let text = PromptComposer.sanitizePersona(r.text)
            return text.isEmpty ? nil : TopicRule(id: r.id.uuidString, phrase: phrase, text: text)
        }
    }

    /// Every saved topic phrase, on or off: the search table indexes all of them (a rule switched on later is found at once).
    var topicPhrases: [TopicPhrase] { rules.compactMap { r in r.topic.map { TopicPhrase(id: r.id.uuidString, phrase: $0) } } }

    // MARK: CRUD

    @discardableResult
    func add(text: String, enabled: Bool = true, id: UUID = UUID(), topic: String? = nil, memory: Bool = false) throws -> Rule {
        let t = try Self.cleaned(text)
        guard rule(id: id) == nil else { throw RuleError.duplicateID(id.uuidString) }
        let r = Rule(id: id, text: t, enabled: enabled, topic: Self.cleanedTopic(topic), memory: memory)
        rules.append(r)
        changed()
        logger.info("[rules] add id=\(r.id.uuidString) chars=\(t.count)")
        return r
    }

    @discardableResult
    func update(id: UUID, text: String? = nil, enabled: Bool? = nil, topic: String?? = nil, memory: Bool? = nil) throws -> Rule {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { throw RuleError.notFound(id.uuidString) }
        var r = rules[i]
        if let text { r.text = try Self.cleaned(text) }
        if let enabled { r.enabled = enabled }
        if let memory { r.memory = memory }
        if let topic { r.topic = Self.cleanedTopic(topic) }
        if r.memory { r.topic = nil }
        rules[i] = r
        changed()
        logger.info("[rules] update id=\(id.uuidString) enabled=\(r.enabled) chars=\(r.text.count)")
        return r
    }

    func delete(id: UUID) throws {
        guard rules.contains(where: { $0.id == id }) else { throw RuleError.notFound(id.uuidString) }
        rules.removeAll { $0.id == id }
        changed()
        logger.info("[rules] delete id=\(id.uuidString)")
    }

    /// Moves the rule one place up (`by` -1) or down (+1); at an end nothing moves.
    func move(id: UUID, by step: Int) throws {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { throw RuleError.notFound(id.uuidString) }
        let j = i + step
        guard rules.indices.contains(j) else { return }
        rules.swapAt(i, j)
        changed()
    }

    /// The text as it is kept: surrounding whitespace trimmed, nothing else altered.
    private static func cleaned(_ text: String) throws -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw RuleError.emptyText }
        return t
    }

    /// The topic phrase as it is kept: surrounding whitespace trimmed; nothing left = an always-rule.
    private static func cleanedTopic(_ topic: String?) -> String? {
        let t = topic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }

    /// Indexes the topic phrases in the search table, text row and vector (set by the pipeline once the timeline is open). A save calls it at once;
    /// a vector the search model could not give then follows in an idle break (`TopicIndexJob`).
    var writeTopicTexts: (([TopicPhrase]) async -> Void)?
    private var topicWrite: Task<Void, Never>?

    /// Returns when every text-row write started by a save has finished.
    func topicTextsWritten() async { await topicWrite?.value }

    private func changed() {
        save()
        push()
        if let write = writeTopicTexts {
            let phrases = topicPhrases, before = topicWrite
            topicWrite = Task { await before?.value; await write(phrases) }
        }
        NotificationCenter.default.post(name: .topicPhrasesChanged, object: nil)
        Task { await refreshUse() }
    }

    private func push() { llm?.setAlwaysRules(alwaysTexts) }

    // MARK: Size and fit (the editor)

    /// Tokens of `text` as the prompt carries it (marker strip applied), with the loaded tokenizer; without a model UTF-8 bytes.
    func tokens(of text: String) -> Int {
        let s = PromptComposer.sanitizePersona(text)
        if let c = llm?.local.context { return c.tokenCountNow(s) }
        return ContextBudget.estimate(s, charsPerToken: nil)
    }

    /// How many of the rules that are on the prompt carries, whole and in list order (the budget's `rulesUsed`), as of the last refresh;
    /// nil before the first. The rules after those are left out whole because they do not fit the window.
    @Published private(set) var inUse: Int?
    /// How many of the memory-writing rules that are on the last note request carried (whole, in list order); nil before the first request.
    /// The rules after those are left out of the note prompt because they do not fit beside a single exchange in what the writer can take.
    @Published var memoryUsed: Int?

    func refreshUse() async {
        guard let llm else { return }
        inUse = (await llm.budgetReport()).budget.rulesUsed
    }

    /// Whether the rule is in the prompt: false only when a refresh says the window has no room for it.
    func isInUse(_ id: UUID) -> Bool {
        guard let r = rule(id: id), r.enabled else { return false }
        if r.memory {   // a memory-writing rule goes to every note prompt that has room for it
            guard let used = memoryUsed else { return true }
            return rules.filter { $0.enabled && $0.memory }.firstIndex { $0.id == id }.map { $0 < used } ?? false
        }
        if r.topic != nil { return true }   // a topic rule is judged per turn against the free cells (the editor shows it)
        guard let used = inUse else { return true }
        return rules.filter { $0.enabled && $0.isAlways }.firstIndex { $0.id == id }.map { $0 < used } ?? false
    }

    /// The size of `text` and where it stands against the loaded model now: whether it fits the free cells, and whether it would be in the
    /// prompt (`inPrompt`): the one rule selection (`RulesBlock.select`, through the provider) over the rules that are on with this text in
    /// its place, or last when it is new. A rule that is already on is already inside `rul`, so its saved size is added back to the free
    /// cells first. nil without a budget.
    /// A topic rule (`topic`) is not part of the system prompt: it is carried with a message, inside the free cells, so its size is the size
    /// of the block with it and it fits when that is not above the free cells.
    func fit(text: String, savedID: UUID?, topic: Bool = false) async -> (tokens: Int, free: Int, fits: Bool, inPrompt: Bool)? {
        guard let llm else { return nil }
        let report = await llm.budgetReport()
        guard report.measured else { return nil }
        if topic {
            let n = tokens(of: RulesBlock.renderTopic([PromptComposer.sanitizePersona(text)]))
            let free = report.budget.free
            return (n, free, n <= free, n <= free)
        }
        var room = report.budget.free
        var texts = alwaysTexts
        var position = texts.count   // a new rule is last
        let enabled = rules.filter { $0.enabled && $0.isAlways }
        if let id = savedID, let saved = rule(id: id), saved.enabled, saved.isAlways, let p = enabled.firstIndex(where: { $0.id == id }) {
            position = p
            if p < report.budget.rulesUsed { room += tokens(of: saved.text) }
            texts[p] = PromptComposer.sanitizePersona(text)
        } else { texts.append(PromptComposer.sanitizePersona(text)) }
        let n = tokens(of: text)
        let used = llm.local.ruleSelection(window: report.budget.window, rules: texts)
        return (n, room, n <= room, used > position)
    }

    // MARK: Persistence

    private struct Document: Codable {
        var version = RuleStore.currentVersion
        var rules: [Rule] = []

        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: K.self)
            version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
            // Entry by entry: one malformed rule never discards the others.
            rules = ((try? c.decodeIfPresent([Lossy<Rule>].self, forKey: .rules)) ?? nil)?.compactMap(\.value) ?? []
        }
        private enum K: String, CodingKey { case version, rules }
    }
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    private func load() {
        var doc = Document()
        if let data = try? Data(contentsOf: fileURL) {
            if let d = try? JSONDecoder().decode(Document.self, from: data) { doc = d } else {
                recoveredFromCorruption = true
                let aside = fileURL.deletingLastPathComponent().appendingPathComponent("rules.corrupt.json")
                try? FileManager.default.removeItem(at: aside)
                try? FileManager.default.moveItem(at: fileURL, to: aside)
                logger.error("[rules] corrupt file moved aside path=\(aside.lastPathComponent)")
            }
        }
        var seen = Set<UUID>()
        rules = doc.rules.filter { seen.insert($0.id).inserted }
        logger.info("[rules] loaded count=\(rules.count)")
    }

    func save() {
        var doc = Document()
        doc.rules = rules
        do {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(doc).write(to: fileURL, options: [.atomic])
            lastSaveError = nil
        } catch {
            lastSaveError = "\(error)"
            logger.error("[rules] save failed \(error)")
        }
    }

    // MARK: State

    func stateJSON() -> [String: Any] {
        ["count": rules.count, "rules": rules.map(\.json), "always": alwaysTexts, "memoryRules": memoryTexts, "memoryRulesInPrompt": memoryUsed.map { Array(memoryTexts.prefix($0)) } ?? memoryTexts, "memoryRulesLeftOut": memoryUsed.map { Array(memoryTexts.dropFirst($0)) } ?? [], "topicRules": topicRules.map { ["id": $0.id, "topic": $0.phrase, "text": $0.text] }, "inUse": inUse ?? NSNull(), "block": RulesBlock.render(alwaysTexts),
         "recoveredFromCorruption": recoveredFromCorruption, "file": fileURL.lastPathComponent]
    }
}

extension Notification.Name {
    /// The saved topic phrases changed (a rule was added, edited, deleted or erased from the index): idle work indexes them.
    static let topicPhrasesChanged = Notification.Name("volocal.topicPhrasesChanged")
}
