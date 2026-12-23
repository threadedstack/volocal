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
            let text = m.content.isEmpty ? renderCalls(m.toolCalls) : m.content + "\n" + renderCalls(m.toolCalls)
            return .obj(["role": .string("assistant"), "content": .string(text)])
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

    /// Argument text -> a typed value (Qwen3.5 parameters and the compact syntax carry text). Unknown fields are guessed.
    static func typed(_ text: String, as kind: ToolField.Kind?) -> ToolValue {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .string?, .enum?: return .string(text)
        case .int?: if let i = Int(t) { return .int(i) }; if let d = Double(t), d == d.rounded(), abs(d) < 1e15 { return .int(Int(d)) }
        case .number?: if let d = Double(t) { return .number(d) }
        case .bool?: if let b = bool(t) { return .bool(b) }
        case .array?, .object?: if let v = ToolJSON.parse(t) { return v }
        case nil:
            if let b = bool(t) { return .bool(b) }
            if let v = ToolJSON.parse(t) { if case .string = v {} else { return v } }
        }
        return .string(text)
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

    /// The one-per-tool system text line list, JSON per tool.
    static func toolsJSON(_ tools: [ToolSpec]) -> [String] { tools.map { ToolJSON.dumps($0.openAIFunction) } }
}

extension ToolGrammar {
    /// The argument fields of `tool` as grammar items, in declared order (the body last).
    mutating func fieldItems(_ tool: ToolSpec, top: Bool, field: (ToolField, String) -> String) -> [(String, Bool)] {
        tool.schema.nativeFields.map { f in (field(f, value(f.kind, top: top)), f.required) }
    }
}
