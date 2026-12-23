import Foundation

// Tool calling (spec 4I): the shared contract. One set of types, one registry and one loop; each model family's
// native call format plugs in as a `ToolFormat`.

/// A typed argument value.
indirect enum ToolValue: Equatable, Codable, Sendable {
    case string(String)
    case int(Int)
    case number(Double)
    case bool(Bool)
    case array([ToolValue])

    /// The value as plain text (prompt rendering, logs).
    var text: String {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .number(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .array(let a): return "[" + a.map(\.text).joined(separator: ", ") + "]"
        }
    }
}

/// One named argument of a tool.
struct ToolField: Equatable, Codable, Sendable {
    indirect enum Kind: Equatable, Codable, Sendable {
        case string, int, number, bool
        case `enum`([String])
        case array(Kind)
    }
    var name: String
    var kind: Kind
    /// One line written for the model.
    var help: String = ""
    var required = true
}

/// A tool's arguments: named fields, in order, and an optional raw `body` for long free text such as code
/// (never escaped by the compact format; native formats carry it as the field named `body`).
struct ToolSchema: Equatable, Codable, Sendable {
    var fields: [ToolField] = []
    /// What the body holds, written for the model; nil = the tool has no body.
    var bodyHelp: String?
    var hasBody: Bool { bodyHelp != nil }
    var isEmpty: Bool { fields.isEmpty && bodyHelp == nil }
    static let none = ToolSchema()
}

/// What a format needs to know about a tool (a `Sendable` snapshot of a `Tool`).
struct ToolSpec: Equatable, Codable, Sendable {
    var name: String
    var description: String
    var schema: ToolSchema
}

/// One call the model asked for.
struct ToolCall: Equatable, Codable, Sendable, Identifiable {
    var id: String
    var name: String
    var args: [String: ToolValue] = [:]
    var body: String?
    init(id: String = "call_" + UUID().uuidString.prefix(8).lowercased(), name: String,
         args: [String: ToolValue] = [:], body: String? = nil) {
        self.id = id; self.name = name; self.args = args; self.body = body
    }
}

/// The outcome of one call.
struct ToolResult: Equatable, Codable, Sendable {
    enum Kind: String, Codable, Sendable { case ok, error, timeout, refused, cancelled }
    var callID: String
    /// The tool's name (formats that render results by name need it).
    var name: String
    var kind: Kind
    var text: String?
    var images: [VisionImage] = []
    /// Ends the tool rounds once every result of the step is final: the spoken reply follows.
    var final = false
}

/// What a running tool may use.
struct ToolContext: Sendable {
    /// Takes the newest camera frame (or DEBUG fixture) at the given longest side, naming its source.
    var capture: @Sendable @MainActor (Int) -> (image: VisionImage, source: String)?
    /// Whether app-initiated network use is allowed now (`NetworkGate`).
    var networkAllowed: @Sendable () -> Bool
    init(capture: @escaping @Sendable @MainActor (Int) -> (image: VisionImage, source: String)? = { _ in nil },
         networkAllowed: @escaping @Sendable () -> Bool = { true }) {
        self.capture = capture; self.networkAllowed = networkAllowed
    }
}

@MainActor
protocol Tool: AnyObject {
    var name: String { get }
    /// One line written for the model.
    var description: String { get }
    var schema: ToolSchema { get }
    /// Whether the tool may be offered right now (e.g. `look`: camera mode `onRequest` and the path can see).
    var enabled: Bool { get }
    var sideEffects: Bool { get }
    /// Refused (`refused`, "needs confirmation") until a confirmation step exists.
    var requiresConfirmation: Bool { get }
    var needsNetwork: Bool { get }
    /// Calls of this tool never run concurrently with each other.
    var serial: Bool { get }
    var timeout: TimeInterval { get }
    /// Said once when the tool is still running after 1.5 s.
    var progressUtterance: String? { get }
    /// Largest result text, in characters (trimmed, truncation noted).
    var maxResultChars: Int { get }
    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult
}

extension Tool {
    var schema: ToolSchema { .none }
    var sideEffects: Bool { false }
    var requiresConfirmation: Bool { false }
    var needsNetwork: Bool { false }
    var serial: Bool { false }
    var timeout: TimeInterval { 10 }
    var progressUtterance: String? { nil }
    var maxResultChars: Int { 1500 }
    var spec: ToolSpec { ToolSpec(name: name, description: description, schema: schema) }
}

/// What a streamed reply parser reports.
enum ToolParseEvent: Equatable, Sendable {
    /// Ordinary reply text, safe to pass on (to the mood parser, TTS).
    case text(String)
    /// A complete call.
    case call(ToolCall)
}

/// Incremental parser for one reply: holds back anything that may be the start of a call until it is decided.
protocol ToolCallStreamParser {
    mutating func feed(_ chunk: String) -> [ToolParseEvent]
    /// End of the reply: flushes held-back text (an unfinished call is dropped and logged, never spoken).
    mutating func finish() -> [ToolParseEvent]
}

/// A model family's native tool-call format (spec 4I "Formats"). Adding a family = adding one adapter.
protocol ToolFormat: Sendable {
    /// Stable id, logged and stored per model (`qwen35`, `hermes`, `llama3`, `lfm2`, `openai`, `compact`).
    var id: String { get }
    /// True when the model's own chat template renders `tools`, assistant `tool_calls` and `tool` messages,
    /// so the prompt goes through the template; false = this adapter writes the markup itself.
    var usesTemplate: Bool { get }
    /// Tool definitions for the system prompt when `usesTemplate` is false (or the template lacks them).
    func systemBlock(_ tools: [ToolSpec]) -> String
    /// An assistant step's calls as the family writes them (history and the generation prefix).
    func renderCalls(_ calls: [ToolCall]) -> String
    /// One result as the family feeds it back: the role it goes in and its text.
    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String)
    /// Whether a result message can carry images; if not, result images go on the next user-side message.
    var resultsCarryImages: Bool { get }
    /// Strings that open a call in this format (the `native` decision watches for them).
    var callOpeners: [String] { get }
    /// GBNF constraining one call block, opener included, to valid syntax, the given tools and their schemas.
    func grammar(_ tools: [ToolSpec]) -> String
    func makeParser(_ tools: [ToolSpec]) -> any ToolCallStreamParser
}

@MainActor
final class ToolRegistry {
    static let shared = ToolRegistry()
    private(set) var tools: [Tool] = []
    func register(_ t: Tool) { tools.removeAll { $0.name == t.name }; tools.append(t) }
    func tool(named n: String) -> Tool? { tools.first { $0.name == n } }
    var enabled: [Tool] { tools.filter { $0.enabled } }
}
