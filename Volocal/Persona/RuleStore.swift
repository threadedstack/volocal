import Foundation

private let logger = VLog.logger("rules")

/// When a rule applies (context plan 4.13): in every prompt, beside a message about a topic, or when memory is written.
/// The raw values are what the file stores. R01a injects `always`; the other two are carried so a rule's `when` is never lost.
enum RuleWhen: String, Codable, CaseIterable, Sendable {
    case always, topic, memory
}

/// A custom rule: user-written text, when it applies, and an on/off switch. It is a setting like a persona, not memory.
struct Rule: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var text: String
    var when: RuleWhen
    var enabled: Bool

    init(id: UUID = UUID(), text: String, when: RuleWhen = .always, enabled: Bool = true) {
        self.id = id; self.text = text; self.when = when; self.enabled = enabled
    }

    var json: [String: Any] { ["id": id.uuidString, "text": text, "when": when.rawValue, "enabled": enabled] }
}

enum RuleError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case emptyText
    case notFound(String)
    case badOrder

    var code: String {
        switch self {
        case .emptyText: return "rule.emptyText"
        case .notFound: return "rule.notFound"
        case .badOrder: return "rule.badOrder"
        }
    }
    var description: String {
        switch self {
        case .emptyText: return "\(code): the rule has no text"
        case .notFound(let k): return "\(code): no rule '\(k)'"
        case .badOrder: return "\(code): the order must list every rule once"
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

    /// The always-rules that are on, in list order, as the prompt gets them: marker strip applied, rules left empty by it dropped.
    var alwaysTexts: [String] {
        rules.filter { $0.enabled && $0.when == .always }.map { PromptComposer.sanitizePersona($0.text) }.filter { !$0.isEmpty }
    }

    // MARK: CRUD

    @discardableResult
    func add(text: String, when: RuleWhen = .always, enabled: Bool = true) throws -> Rule {
        let t = try Self.cleaned(text)
        let r = Rule(text: t, when: when, enabled: enabled)
        rules.append(r)
        changed()
        logger.info("[rules] add id=\(r.id.uuidString) when=\(when.rawValue) chars=\(t.count)")
        return r
    }

    @discardableResult
    func update(id: UUID, text: String? = nil, enabled: Bool? = nil) throws -> Rule {
        guard let i = rules.firstIndex(where: { $0.id == id }) else { throw RuleError.notFound(id.uuidString) }
        var r = rules[i]
        if let text { r.text = try Self.cleaned(text) }
        if let enabled { r.enabled = enabled }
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

    /// The whole order at once (every rule once).
    func reorder(ids: [UUID]) throws {
        guard ids.count == rules.count, Set(ids) == Set(rules.map(\.id)) else { throw RuleError.badOrder }
        rules = ids.compactMap { id in rules.first { $0.id == id } }
        changed()
    }

    /// The text as it is kept: surrounding whitespace trimmed, nothing else altered.
    private static func cleaned(_ text: String) throws -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw RuleError.emptyText }
        return t
    }

    private func changed() {
        save()
        push()
    }

    private func push() { llm?.setAlwaysRules(alwaysTexts) }

    // MARK: Size and fit (the editor)

    /// Tokens of `text` as the prompt carries it (marker strip applied), with the loaded tokenizer; without a model UTF-8 bytes.
    func tokens(of text: String) -> Int {
        let s = PromptComposer.sanitizePersona(text)
        if let c = llm?.local.context { return c.tokenCountNow(s) }
        return ContextBudget.estimate(s, charsPerToken: nil)
    }

    /// Whether `text` fits the free cells of the loaded model now. A rule that is already on is already inside `rul`, so its
    /// saved size is added back to the free cells before the new size is compared. nil without a budget to compare to.
    func fit(text: String, savedID: UUID?) async -> (tokens: Int, free: Int, fits: Bool)? {
        guard let llm else { return nil }
        let report = await llm.budgetReport()
        guard report.measured else { return nil }
        var room = report.budget.free
        if let id = savedID, let saved = rule(id: id), saved.enabled, saved.when == .always { room += tokens(of: saved.text) }
        let n = tokens(of: text)
        return (n, room, n <= room)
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
        ["count": rules.count, "rules": rules.map(\.json), "always": alwaysTexts, "block": RulesBlock.render(alwaysTexts),
         "recoveredFromCorruption": recoveredFromCorruption, "file": fileURL.lastPathComponent]
    }
}
