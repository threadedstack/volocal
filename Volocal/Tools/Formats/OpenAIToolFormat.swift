import Foundation

private let logger = VLog.logger("tool")

/// The remote LLM's tool format (spec 4I "OpenAI API"): `tools` in the request, assistant `tool_calls`, `tool`
/// role messages with `tool_call_id`, streamed `tool_calls` deltas. The server (llama-server `--jinja`, or any
/// OpenAI-compatible one) renders and parses the model's own native format, so parallel calls are native and
/// nothing here is written into the prompt or grammar.
struct OpenAIToolFormat: ToolFormat {
    var id: String { "openai" }
    var maxParallelCalls: Int { 16 }
    var templateRendersTools: Bool { true }
    var templateRendersCalls: Bool { true }
    var templateKwargs: [ToolArg] { [] }
    var resultsCarryImages: Bool { false }
    var callOpener: String { "" }

    /// The text a synthetic user message carries when result images have no user message to ride on.
    static let imageCarrierText = "(image from the tool result)"

    // MARK: Request

    func templateTools(_ tools: [ToolSpec]) -> [ToolValue] {
        tools.map { t in
            var function: [ToolArg] = [ToolArg(key: "name", value: .string(t.name)),
                                       ToolArg(key: "description", value: .string(t.description))]
            function.append(ToolArg(key: "parameters", value: Self.parameters(t.schema)))
            return .object([ToolArg(key: "type", value: .string("function")), ToolArg(key: "function", value: .object(function))])
        }
    }

    /// JSON schema of a tool's arguments: its fields in order, then `body` (a string field) when it has one.
    static func parameters(_ s: ToolSchema) -> ToolValue {
        var props: [ToolArg] = []
        var required: [ToolValue] = []
        for f in s.fields {
            props.append(ToolArg(key: f.name, value: kindSchema(f.kind, help: f.help)))
            if f.required { required.append(.string(f.name)) }
        }
        if let help = s.bodyHelp {
            props.append(ToolArg(key: "body", value: .object([ToolArg(key: "type", value: .string("string")),
                                                              ToolArg(key: "description", value: .string(help))])))
        }
        var out: [ToolArg] = [ToolArg(key: "type", value: .string("object")), ToolArg(key: "properties", value: .object(props))]
        if !required.isEmpty { out.append(ToolArg(key: "required", value: .array(required))) }
        return .object(out)
    }

    private static func kindSchema(_ k: ToolField.Kind, help: String = "") -> ToolValue {
        var o: [ToolArg] = []
        switch k {
        case .string: o.append(ToolArg(key: "type", value: .string("string")))
        case .int: o.append(ToolArg(key: "type", value: .string("integer")))
        case .number: o.append(ToolArg(key: "type", value: .string("number")))
        case .bool: o.append(ToolArg(key: "type", value: .string("boolean")))
        case .enum(let values):
            o.append(ToolArg(key: "type", value: .string("string")))
            o.append(ToolArg(key: "enum", value: .array(values.map { .string($0) })))
        case .array(let item):
            o.append(ToolArg(key: "type", value: .string("array")))
            o.append(ToolArg(key: "items", value: kindSchema(item)))
        case .object(let fields):
            guard case .object(let inner) = parameters(ToolSchema(fields: fields)) else { break }
            o = inner
        }
        if !help.isEmpty { o.append(ToolArg(key: "description", value: .string(help))) }
        return .object(o)
    }

    func templateMessage(_ m: ChatMessage) -> ToolValue {
        var o: [ToolArg] = [ToolArg(key: "role", value: .string(m.role.rawValue)), ToolArg(key: "content", value: .string(m.content))]
        if m.role == .assistant, !m.toolCalls.isEmpty {
            o.append(ToolArg(key: "tool_calls", value: .array(m.toolCalls.map { c in
                .object([ToolArg(key: "id", value: .string(c.id)), ToolArg(key: "type", value: .string("function")),
                         ToolArg(key: "function", value: .object([ToolArg(key: "name", value: .string(c.name)),
                                                                 ToolArg(key: "arguments", value: .string(Self.argumentsJSON(c)))]))])
            })))
        }
        if m.role == .tool, let id = m.toolCallID { o.append(ToolArg(key: "tool_call_id", value: .string(id))) }
        return .object(o)
    }

    /// A call's arguments as the JSON text OpenAI carries: keys in the order the model wrote them, then `body`.
    static func argumentsJSON(_ c: ToolCall) -> String {
        var args = c.args
        if let b = c.body { args.append(ToolArg(key: "body", value: .string(b))) }
        return json(.object(args))
    }

    // MARK: Markup path (unused: the server renders)

    func systemBlock(_ tools: [ToolSpec]) -> String { "" }
    func renderCalls(_ calls: [ToolCall]) -> String { Self.json(.array(calls.map { c in
        .object([ToolArg(key: "name", value: .string(c.name)), ToolArg(key: "arguments", value: .string(Self.argumentsJSON(c)))])
    })) }
    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String) { (.tool, result.text ?? "") }
    func grammar(_ tools: [ToolSpec]) -> String { "" }
    func makeParser(tools: [ToolSpec], thinking: ThinkingMode) -> any ToolCallStreamParser { PassThroughParser() }

    /// Result images ride on the next user message (before its own images); with no user message left in the
    /// conversation (results are the last thing) or an assistant reply first, a user message carries them.
    func place(_ messages: [ChatMessage]) -> [ChatMessage] {
        guard messages.contains(where: { $0.role == .tool && !$0.images.isEmpty }) else { return messages }
        var out: [ChatMessage] = []
        var pending: [VisionImage] = []
        func flush() {
            if !pending.isEmpty { out.append(ChatMessage(role: .user, content: Self.imageCarrierText, images: pending)); pending = [] }
        }
        for var m in messages {
            switch m.role {
            case .tool:
                pending += m.images
                m.images = []
                out.append(m)
            case .user:
                if !pending.isEmpty { m.images = pending + m.images; pending = [] }
                out.append(m)
            default:
                flush()
                out.append(m)
            }
        }
        flush()
        return out
    }

    // MARK: Ordered JSON

    /// JSON text of a value, object keys in their stored order.
    static func json(_ v: ToolValue) -> String {
        switch v {
        case .null: return "null"
        case .string(let s): return quote(s)
        case .int(let i): return String(i)
        case .number(let d): return d.isFinite ? String(d) : "null"
        case .bool(let b): return b ? "true" : "false"
        case .array(let a): return "[" + a.map(json).joined(separator: ",") + "]"
        case .object(let o): return "{" + o.map { quote($0.key) + ":" + json($0.value) }.joined(separator: ",") + "}"
        }
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }

    /// Foundation form (for tests and for dictionaries; key order is lost there).
    static func foundation(_ v: ToolValue) -> Any {
        switch v {
        case .null: return NSNull()
        case .string(let s): return s
        case .int(let i): return i
        case .number(let d): return d
        case .bool(let b): return b
        case .array(let a): return a.map(foundation)
        case .object(let o): return Dictionary(o.map { ($0.key, foundation($0.value)) }, uniquingKeysWith: { _, b in b })
        }
    }

    /// Parses JSON keeping object key order; nil when it is not valid JSON.
    static func parseJSON(_ text: String) -> ToolValue? {
        var p = OrderedJSONParser(Array(text.utf8))
        return p.parseDocument()
    }
}

private struct PassThroughParser: ToolCallStreamParser {
    mutating func feed(_ chunk: String) -> [ToolParseEvent] { chunk.isEmpty ? [] : [.text(chunk)] }
    mutating func finish() -> [ToolParseEvent] { [] }
}

/// Collects the streamed `tool_calls` deltas of one reply: by `index`, several calls at once, the name and the
/// arguments arriving in pieces.
struct OpenAIToolCallAccumulator {
    private struct Slot { var id = "", name = "", arguments = "" }
    private var slots: [Int: Slot] = [:]
    private var order: [Int] = []
    private var lastKey = -1
    private var nextAnonymous = 1000
    var isEmpty: Bool { slots.isEmpty }

    mutating func add(_ deltas: [[String: Any]]) {
        for d in deltas {
            let fn = d["function"] as? [String: Any]
            let id = d["id"] as? String
            let key: Int
            if let i = d["index"] as? Int { key = i }
            else if let id, !id.isEmpty, slots[lastKey]?.id != id { key = nextAnonymous; nextAnonymous += 1 }   // no index: a new id starts a new call
            else { key = lastKey >= 0 ? lastKey : 0 }
            lastKey = key
            if slots[key] == nil { slots[key] = Slot(); order.append(key) }
            if let id, !id.isEmpty { slots[key]!.id = id }
            // The name arrives once; a repeat of the same name changes nothing.
            if let n = fn?["name"] as? String, !n.isEmpty, slots[key]!.name.isEmpty { slots[key]!.name = n }
            switch fn?["arguments"] {
            case let a as String: slots[key]!.arguments += a
            case nil, is NSNull: break
            case let other?:
                // A server that sends the arguments as an object or array instead of a JSON string (key order is its own).
                if JSONSerialization.isValidJSONObject(other), let data = try? JSONSerialization.data(withJSONObject: other, options: [.sortedKeys]) {
                    slots[key]!.arguments = String(decoding: data, as: UTF8.self)
                }
            }
        }
    }

    /// The complete calls, by index order. A slot without a name is dropped. `tools` tells which tools carry a
    /// `body` (taken out of the arguments).
    func calls(tools: [ToolSpec]) -> [ToolCall] {
        order.sorted().compactMap { k in
            guard let s = slots[k], !s.name.isEmpty else { return nil }
            let id = s.id.isEmpty ? nil : s.id
            func make(args: [ToolArg] = [], body: String? = nil, invalid: String? = nil) -> ToolCall {
                id.map { ToolCall(id: $0, name: s.name, args: args, body: body, invalidArguments: invalid) }
                    ?? ToolCall(name: s.name, args: args, body: body, invalidArguments: invalid)
            }
            let raw = s.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty || raw == "null" { return make() }
            guard let v = OpenAIToolFormat.parseJSON(raw), case .object(var args) = v else {
                logger.warning("[tool] remote call \(s.name) has invalid arguments (\(raw.count) chars)")
                return make(invalid: raw)
            }
            var body: String?
            if tools.first(where: { $0.name == s.name })?.schema.hasBody == true,
               let i = args.firstIndex(where: { $0.key == "body" }), case .string(let b) = args[i].value {
                body = b; args.remove(at: i)
            }
            return make(args: args, body: body)
        }
    }
}

/// Recursive-descent JSON parser that keeps object key order (JSONSerialization does not).
private struct OrderedJSONParser {
    let b: [UInt8]
    var i = 0
    init(_ bytes: [UInt8]) { b = bytes }

    mutating func parseDocument() -> ToolValue? {
        guard let v = value(depth: 0) else { return nil }
        ws()
        return i == b.count ? v : nil
    }

    private mutating func ws() { while i < b.count, b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D || b[i] == 0x09 { i += 1 } }

    private mutating func value(depth: Int) -> ToolValue? {
        guard depth < 64 else { return nil }
        ws()
        guard i < b.count else { return nil }
        switch b[i] {
        case UInt8(ascii: "{"):
            i += 1
            var out: [ToolArg] = []
            ws()
            if i < b.count, b[i] == UInt8(ascii: "}") { i += 1; return .object(out) }
            while true {
                ws()
                guard let k = string() else { return nil }
                ws()
                guard i < b.count, b[i] == UInt8(ascii: ":") else { return nil }
                i += 1
                guard let v = value(depth: depth + 1) else { return nil }
                out.append(ToolArg(key: k, value: v))
                ws()
                guard i < b.count else { return nil }
                if b[i] == UInt8(ascii: ",") { i += 1; continue }
                if b[i] == UInt8(ascii: "}") { i += 1; return .object(out) }
                return nil
            }
        case UInt8(ascii: "["):
            i += 1
            var out: [ToolValue] = []
            ws()
            if i < b.count, b[i] == UInt8(ascii: "]") { i += 1; return .array(out) }
            while true {
                guard let v = value(depth: depth + 1) else { return nil }
                out.append(v)
                ws()
                guard i < b.count else { return nil }
                if b[i] == UInt8(ascii: ",") { i += 1; continue }
                if b[i] == UInt8(ascii: "]") { i += 1; return .array(out) }
                return nil
            }
        case UInt8(ascii: "\""): return string().map { .string($0) }
        case UInt8(ascii: "t"): return literal("true") ? .bool(true) : nil
        case UInt8(ascii: "f"): return literal("false") ? .bool(false) : nil
        case UInt8(ascii: "n"): return literal("null") ? .null : nil
        default: return number()
        }
    }

    private mutating func literal(_ s: String) -> Bool {
        let u = Array(s.utf8)
        guard i + u.count <= b.count, Array(b[i..<i + u.count]) == u else { return false }
        i += u.count
        return true
    }

    /// JSON number grammar: -?(0|[1-9][0-9]*)(.[0-9]+)?([eE][+-]?[0-9]+)?
    private mutating func number() -> ToolValue? {
        let start = i
        func digits() -> Int { var n = 0; while i < b.count, b[i] >= 0x30, b[i] <= 0x39 { i += 1; n += 1 }; return n }
        if i < b.count, b[i] == UInt8(ascii: "-") { i += 1 }
        if i < b.count, b[i] == UInt8(ascii: "0") { i += 1 }
        else if digits() == 0 { return nil }
        var isInt = true
        if i < b.count, b[i] == UInt8(ascii: ".") {
            i += 1; isInt = false
            if digits() == 0 { return nil }
        }
        if i < b.count, b[i] == UInt8(ascii: "e") || b[i] == UInt8(ascii: "E") {
            i += 1; isInt = false
            if i < b.count, b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-") { i += 1 }
            if digits() == 0 { return nil }
        }
        guard let text = String(bytes: b[start..<i], encoding: .utf8) else { return nil }
        if isInt, let n = Int(text) { return .int(n) }
        return Double(text).flatMap { $0.isFinite ? .number($0) : nil }
    }

    private mutating func string() -> String? {
        guard i < b.count, b[i] == UInt8(ascii: "\"") else { return nil }
        i += 1
        var bytes: [UInt8] = []
        while i < b.count {
            let c = b[i]
            if c == UInt8(ascii: "\"") { i += 1; return String(bytes: bytes, encoding: .utf8) }
            if c == UInt8(ascii: "\\") {
                i += 1
                guard i < b.count else { return nil }
                switch b[i] {
                case UInt8(ascii: "n"): bytes.append(0x0A)
                case UInt8(ascii: "t"): bytes.append(0x09)
                case UInt8(ascii: "r"): bytes.append(0x0D)
                case UInt8(ascii: "b"): bytes.append(0x08)
                case UInt8(ascii: "f"): bytes.append(0x0C)
                case UInt8(ascii: "/"): bytes.append(0x2F)
                case UInt8(ascii: "\\"): bytes.append(0x5C)
                case UInt8(ascii: "\""): bytes.append(0x22)
                case UInt8(ascii: "u"):
                    guard var cp = hex4() else { return nil }
                    if cp >= 0xD800 && cp < 0xDC00 {   // high surrogate: needs the low one
                        guard i + 2 < b.count, b[i + 1] == UInt8(ascii: "\\"), b[i + 2] == UInt8(ascii: "u") else { return nil }
                        i += 2
                        guard let lo = hex4(), lo >= 0xDC00, lo < 0xE000 else { return nil }
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                    }
                    guard let u = Unicode.Scalar(cp) else { return nil }
                    bytes.append(contentsOf: Array(String(Character(u)).utf8))
                default: return nil
                }
                i += 1
            } else {
                if c < 0x20 { return nil }
                bytes.append(c); i += 1
            }
        }
        return nil
    }

    /// At the `u`: reads 4 hex digits, leaves `i` on the last one.
    private mutating func hex4() -> UInt32? {
        guard i + 4 < b.count else { return nil }
        var v: UInt32 = 0
        for k in 1...4 {
            let c = b[i + k]
            let d: UInt32
            switch c {
            case 0x30...0x39: d = UInt32(c - 0x30)
            case 0x41...0x46: d = UInt32(c - 0x41 + 10)
            case 0x61...0x66: d = UInt32(c - 0x61 + 10)
            default: return nil
            }
            v = v << 4 | d
        }
        i += 4
        return v
    }
}
