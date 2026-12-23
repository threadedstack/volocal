import Foundation

/// Defaults and helpers shared by the family adapters (spec 4I "Formats").
extension ToolFormat {
    var templateKwargs: [ToolArg] { [] }
    var resultsCarryImages: Bool { true }

    func templateTools(_ tools: [ToolSpec]) -> [ToolValue] { tools.map(\.openAIFunction) }

    /// One message the way an OpenAI-style template reads it: `tool_calls` with `arguments` as an ordered mapping when the
    /// template renders them, else the calls written into the content.
    func templateMessage(_ m: ChatMessage) -> ToolValue {
        switch m.role {
        case .assistant where m.toolCallText != nil:
            return .obj(["role": .string("assistant"), "content": .string(m.content + (m.toolCallText ?? ""))])
        case .assistant where !m.toolCalls.isEmpty:
            if templateRendersCalls {
                let calls = m.toolCalls.map { c in
                    ToolValue.obj(["id": .string(c.id), "type": .string("function"),
                                   "function": .obj(["name": .string(c.name), "arguments": .object(c.nativeArgs)])])
                }
                return .obj(["role": .string("assistant"), "content": .string(m.content), "tool_calls": .array(calls)])
            }
            return .obj(["role": .string("assistant"), "content": .string(ToolFormats.joinCalls(m.content, renderCalls(m.toolCalls), formatID: id))])
        case .tool:
            return .obj(["role": .string("tool"), "tool_call_id": .string(m.toolCallID ?? ""), "content": .string(m.content)])
        default:
            return .obj(["role": .string(m.role.rawValue), "content": .string(m.content)])
        }
    }

    func place(_ messages: [ChatMessage]) -> [ChatMessage] {
        ToolFormats.moveImages(messages, resultsCarryImages: resultsCarryImages)
    }
}

enum ToolFormats {
    /// Result images a family cannot carry move onto the next user-side message (where the media markers go); with no
    /// later user message they stay on the result.
    static func moveImages(_ messages: [ChatMessage], resultsCarryImages: Bool) -> [ChatMessage] {
        guard !resultsCarryImages, messages.contains(where: { $0.role == .tool && !$0.images.isEmpty }) else { return messages }
        var out = messages
        for i in out.indices where out[i].role == .tool && !out[i].images.isEmpty {
            guard let j = out[(i + 1)...].firstIndex(where: { $0.role == .user }) else { continue }
            out[j].images = out[i].images + out[j].images
            out[i].images = []
        }
        return out
    }

    /// The declared kind of `field` of `tool` (the body is a string); nil for an unknown tool or field.
    static func kind(of field: String, in tool: String, _ tools: [ToolSpec]) -> ToolField.Kind? {
        tools.first { $0.name == tool }?.schema.nativeFields.first { $0.name == field }?.kind
    }

    /// What separates spoken text from the call that follows it, as each family's own template writes it.
    static func callSeparator(formatID: String) -> String {
        switch formatID {
        case "qwen35": return "\n\n"
        case "lfm2": return ""
        default: return "\n"
        }
    }

    /// Spoken text followed by calls (one rule for the template and markup paths).
    static func joinCalls(_ content: String, _ calls: String, formatID: String) -> String {
        content.isEmpty ? calls : content + callSeparator(formatID: formatID) + calls
    }

    /// Argument text -> a value of the declared kind; nil when the text is not one. Unknown fields are guessed.
    static func typed(_ text: String, as kind: ToolField.Kind?) -> ToolValue? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .string?, .enum?: return .string(text)
        case .int?:
            if let i = Int(t) { return .int(i) }
            if let d = Double(t), d == d.rounded(), abs(d) < 1e15 { return .int(Int(d)) }
            return nil
        case .number?: return Double(t).map { .number($0) }
        case .bool?: return bool(t).map { .bool($0) }
        case .array?, .object?: return ToolJSON.parse(t)
        case nil:
            if let b = bool(t) { return .bool(b) }
            if let v = ToolJSON.parse(t) { if case .string = v {} else { return v } }
            return .string(text)
        }
    }

    // MARK: Validation (never silently mistype)

    /// Why `args` do not fit `tool`'s schema (a wrong type, a missing required argument), nil when they do.
    static func problem(_ args: [ToolArg], tool: ToolSpec) -> String? {
        for f in tool.schema.nativeFields {
            guard let a = args.first(where: { $0.key == f.name }) else {
                if f.required { return "missing required argument \(f.name)" }
                continue
            }
            if let p = mismatch(a.value, f.kind, path: f.name) { return p }
        }
        return nil
    }

    private static func mismatch(_ v: ToolValue, _ kind: ToolField.Kind, path: String) -> String? {
        func bad(_ want: String) -> String { "\(path): expected \(want), got \(ToolJSON.dumps(v).prefix(60))" }
        switch (kind, v) {
        case (.string, .string), (.int, .int), (.number, .int), (.number, .number), (.bool, .bool): return nil
        case (.int, .number(let d)): return d == d.rounded() ? nil : bad("an integer")
        case (.enum(let cases), .string(let s)): return cases.contains(s) ? nil : bad("one of \(cases.joined(separator: ", "))")
        case (.array(let k), .array(let items)):
            for (i, x) in items.enumerated() { if let p = mismatch(x, k, path: "\(path)[\(i)]") { return p } }
            return nil
        case (.object(let fields), .object(let members)):
            for f in fields {
                guard let m = members.first(where: { $0.key == f.name }) else { if f.required { return "\(path): missing \(f.name)" }; continue }
                if let p = mismatch(m.value, f.kind, path: path + "." + f.name) { return p }
            }
            return nil
        case (.string, _): return bad("a string")
        case (.int, _): return bad("an integer")
        case (.number, _): return bad("a number")
        case (.bool, _): return bad("true or false")
        case (.enum, _): return bad("a string")
        case (.array, _): return bad("an array")
        case (.object, _): return bad("an object")
        }
    }

    /// A call of a registered tool whose arguments cannot be used: the loop answers it with an error the model can read.
    static func invalid(name: String, reason: String, raw: String, id: String? = nil) -> ToolCall {
        let text = "\(reason). Arguments as written: \(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))"
        guard let id else { return ToolCall(name: name, invalidArguments: text) }
        return ToolCall(id: id, name: name, invalidArguments: text)
    }

    /// The first registered tool name followed by `(` or written as `"name": "x"` / `<function=x>` in broken call text.
    static func salvageName(_ raw: String, tools: [ToolSpec]) -> String? {
        var best: (Int, String)?
        for t in tools {
            for pat in [t.name + "(", "\"" + t.name + "\"", "=" + t.name + ">", "call:" + t.name] {
                if let r = raw.range(of: pat) {
                    let d = raw.distance(from: raw.startIndex, to: r.lowerBound)
                    if best == nil || d < best!.0 { best = (d, t.name) }
                }
            }
        }
        return best?.1
    }

    static func bool(_ t: String) -> Bool? {
        switch t.lowercased() { case "true": return true; case "false": return false; default: return nil }
    }

    /// Plain-text form of a value (Qwen3.5 parameter text: Python `str()`, JSON for containers).
    static func plain(_ v: ToolValue) -> String {
        switch v {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .number(let d): return ToolJSON.number(d)
        case .bool(let b): return b ? "True" : "False"
        case .null: return "None"
        case .array, .object: return ToolJSON.dumps(v)
        }
    }

    static func resultText(_ r: ToolResult) -> String { r.text ?? r.kind.rawValue }

    /// The calls of a Python-style block (`name(key=value, ...)`, LFM2 and Gemma 3). A registered tool whose call cannot be read
    /// gives an invalid-arguments call; a block with no registered tool name gives nil.
    static func pythonCalls(_ inner: String, tools: [ToolSpec]) -> [ToolCall]? {
        if let calls = ToolJSON.parsePyCalls(inner) {
            return calls.map { ToolCall.make(name: $0.name, args: $0.args, tools: tools, raw: inner) }
        }
        return salvageName(inner, tools: tools).map { [invalid(name: $0, reason: "the call is not valid Python call syntax", raw: inner)] }
    }

    /// The one-per-tool system text line list, JSON per tool.
    static func toolsJSON(_ tools: [ToolSpec]) -> [String] { tools.map { ToolJSON.dumps($0.openAIFunction) } }
}

extension ToolGrammar {
    /// The argument fields of `tool` as grammar items, in declared order (the body last).
    mutating func fieldItems(_ tool: ToolSpec, top: Bool, field: (ToolField, String) -> String) -> [(String, Bool)] {
        tool.schema.nativeFields.map { f in (field(f, value(f.kind, top: top)), f.required) }
    }
}
