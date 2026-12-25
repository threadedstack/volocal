import Foundation

// Tool calling (spec 4I): the shared contract. One set of types, one registry and one loop; each model family's
// native call format plugs in as a `ToolFormat`.

/// A typed, JSON-like value. Objects keep their key order (rendered prompts must be byte-stable across
/// launches, or prompt prefixes and checkpoints never match).
indirect enum ToolValue: Equatable, Codable, Sendable {
    case null
    case string(String)
    case int(Int)
    case number(Double)
    case bool(Bool)
    case array([ToolValue])
    case object([ToolArg])

    /// The value as plain text (prompt rendering, logs).
    var text: String {
        switch self {
        case .null: return "null"
        case .string(let s): return s
        case .int(let i): return String(i)
        case .number(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .array(let a): return "[" + a.map(\.text).joined(separator: ", ") + "]"
        case .object(let o): return "{" + o.map { "\($0.key): \($0.value.text)" }.joined(separator: ", ") + "}"
        }
    }
}

/// One named value, kept in order.
struct ToolArg: Equatable, Codable, Sendable {
    var key: String
    var value: ToolValue
}

/// One named argument of a tool.
struct ToolField: Equatable, Codable, Sendable {
    indirect enum Kind: Equatable, Codable, Sendable {
        case string, int, number, bool
        case `enum`([String])
        case array(Kind)
        case object([ToolField])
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
    /// Its results end the tool rounds (e.g. `look`): the spoken reply follows.
    var final = false
    /// A wording tuned for the small on-device model, used instead of `description` when a model is offered the tool (a remote
    /// server is sent the same tool block as the local prompt holds, `RemoteOpenAIProvider`).
    var localDescription: String?
    /// The spec as the on-device model sees it.
    var forLocal: ToolSpec { var t = self; if let d = localDescription { t.description = d }; return t }
}

/// One call the model asked for.
struct ToolCall: Equatable, Codable, Sendable, Identifiable {
    var id: String
    var name: String
    /// In the order the model wrote them.
    var args: [ToolArg] = []
    var body: String?
    /// The raw arguments text when the model's arguments were not valid JSON (`args` is empty then). The loop
    /// answers such a call with an `.error` result the model can read and fix; it is never written back into a prompt.
    var invalidArguments: String?
    init(id: String = "call_" + UUID().uuidString.prefix(8).lowercased(), name: String,
         args: [ToolArg] = [], body: String? = nil, invalidArguments: String? = nil) {
        self.id = id; self.name = name; self.args = args; self.body = body; self.invalidArguments = invalidArguments
    }
    func arg(_ key: String) -> ToolValue? { args.first { $0.key == key }?.value }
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

extension ToolResult {
    private enum CodingKeys: String, CodingKey { case callID, name, kind, text, images, final }
    /// Persisted without pixels (about 0.8 MB per image); the live history keeps them while the image is in view.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(callID, forKey: .callID); try c.encode(name, forKey: .name); try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(text, forKey: .text); try c.encode(images.map { $0.withoutPixels() }, forKey: .images)
        try c.encode(final, forKey: .final)
    }
}

/// What a running tool may use.
struct ToolContext: Sendable {
    /// Takes the newest camera frame (or DEBUG fixture) at the given longest side, naming its source.
    /// Off the main thread: the conversion of the frame never runs on main (it hops there only for tiny state reads).
    var capture: @Sendable (Int) async -> (image: VisionImage, source: String)?
    /// Whether app-initiated network use is allowed now (`NetworkGate`).
    var networkAllowed: @Sendable () -> Bool
    /// A per-conversation scratch directory a tool may read and write (future file/code tools).
    var workDirectory: URL
    init(capture: @escaping @Sendable (Int) async -> (image: VisionImage, source: String)? = { _ in nil },
         networkAllowed: @escaping @Sendable () -> Bool = { true },
         workDirectory: URL = FileManager.default.temporaryDirectory) {
        self.capture = capture; self.networkAllowed = networkAllowed; self.workDirectory = workDirectory
    }
}

/// A tool. Not tied to the main actor: calls of one step run concurrently, and slow work (network, code)
/// must never block the UI. A tool needing main-actor state hops there itself (`ToolContext.capture` does).
/// `run` must be cooperatively cancellable (`Task.isCancelled`): a timeout or barge-in cancels it.
protocol Tool: AnyObject, Sendable {
    var name: String { get }
    /// One line written for the model.
    var description: String { get }
    var schema: ToolSchema { get }
    /// Whether the tool may be offered right now (e.g. `look`: camera mode `onRequest` and the path can see).
    @MainActor var enabled: Bool { get }
    var sideEffects: Bool { get }
    /// Refused (`refused`, "needs confirmation") until a confirmation step exists.
    var requiresConfirmation: Bool { get }
    var needsNetwork: Bool { get }
    /// Calls whose tools share a non-nil group never run concurrently with each other.
    var concurrencyGroup: String? { get }
    /// A limit the tool declares for a real reason (nil = none: the tool runs until it finishes or is cancelled). A declared limit is
    /// user-configurable in Settings (`ToolLimits`).
    var timeout: TimeInterval? { get }
    /// Largest result text, in characters (trimmed, truncation noted).
    var maxResultChars: Int { get }
    /// Its results end the tool rounds.
    var final: Bool { get }
    /// See `ToolSpec.localDescription`.
    var localDescription: String? { get }
    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult
}

extension Tool {
    var schema: ToolSchema { .none }
    var sideEffects: Bool { false }
    var requiresConfirmation: Bool { false }
    var needsNetwork: Bool { false }
    var concurrencyGroup: String? { nil }
    var timeout: TimeInterval? { nil }
    var maxResultChars: Int { 1500 }
    var final: Bool { false }
    var localDescription: String? { nil }
    var spec: ToolSpec { ToolSpec(name: name, description: description, schema: schema, final: final, localDescription: localDescription) }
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
/// Rendering must be byte-stable for equal inputs (prompt prefixes and checkpoints depend on it).
protocol ToolFormat: Sendable {
    /// Stable id, logged and stored per model (`qwen35`, `hermes`, `llama3`, `lfm2`, `gemma3`, `openai`, `compact`).
    var id: String { get }
    /// Most calls the family can make in one step (Llama 3.2 and Gemma 3: 1).
    var maxParallelCalls: Int { get }

    // Template path: the model's own Jinja template renders tools / calls / results when it supports them.
    /// True when the template renders `tools`; false = `systemBlock` is added to the system prompt instead.
    var templateRendersTools: Bool { get }
    /// True when the template renders assistant `tool_calls`; false = calls go into the content (`renderCalls`).
    var templateRendersCalls: Bool { get }
    /// Tool definitions as the template expects them (OpenAI `{type:function,function:{name,description,parameters}}`).
    func templateTools(_ tools: [ToolSpec]) -> [ToolValue]
    /// One message as the template expects it (`tool_calls` with `arguments` as an ordered mapping, `tool` role, …).
    func templateMessage(_ m: ChatMessage) -> ToolValue
    /// Extra template variables (e.g. Llama 3.2 `tools_in_user_message: false`, so the tools stay in the system
    /// prompt and the cached prefix survives history sliding).
    var templateKwargs: [ToolArg] { get }

    // Markup path (families/templates without tool support, and the exact text the model generates).
    /// Tool definitions for the system prompt when `templateRendersTools` is false.
    func systemBlock(_ tools: [ToolSpec]) -> String
    /// An assistant step's calls exactly as the model writes them (the grammar emits this canonical form).
    func renderCalls(_ calls: [ToolCall]) -> String
    /// One result as the family feeds it back: the role it goes in and its text.
    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String)
    /// Whether a result message can carry images.
    var resultsCarryImages: Bool { get }
    /// Moves result images the family cannot carry onto the next user-side message (as media markers).
    func place(_ messages: [ChatMessage]) -> [ChatMessage]

    // Generation.
    /// The text the model writes to start a call (Qwen3.5 `<tool_call>`, LFM2 `<|tool_call_start|>`, Llama `{`).
    var callOpener: String { get }
    /// GBNF for one call block (opener included): valid syntax, these tools, their schemas; lazy, triggered by the opener.
    func grammar(_ tools: [ToolSpec]) -> String
    /// Parser for one streamed reply. With thinking on, reasoning precedes calls and a call inside reasoning ends it.
    func makeParser(tools: [ToolSpec], thinking: ThinkingMode) -> any ToolCallStreamParser
}

@MainActor
final class ToolRegistry {
    static let shared = ToolRegistry()
    private(set) var tools: [any Tool] = []
    func register(_ t: any Tool) { tools.removeAll { $0.name == t.name }; tools.append(t); ToolLimits.shared.declare(t.name, t.timeout) }
    func tool(named n: String) -> (any Tool)? { tools.first { $0.name == n } }
    var enabled: [any Tool] { tools.filter { $0.enabled } }
    /// What the model is offered this turn, in registration order (stable prompt text).
    func enabledSpecs() -> [ToolSpec] { enabled.map(\.spec) }
}
