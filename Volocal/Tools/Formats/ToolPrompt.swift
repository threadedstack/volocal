import Foundation
import Jinja

/// The tools of a turn plus the format they are written in: everything a prompt renderer needs (spec 4I). Two paths:
/// a template that renders tools (`format.templateRendersTools`) gets `tools`, `tool_calls`, `tool` messages and the
/// format's kwargs through Jinja; any other template (or a preset) gets plain messages from `markupMessages`.
struct ToolPrompt: Sendable {
    var format: any ToolFormat
    var tools: [ToolSpec]

    init(format: any ToolFormat, tools: [ToolSpec]) { self.format = format; self.tools = tools }

    /// The role name results carry in the markup path: Llama 3 writes tool output in the `ipython` role.
    var toolRoleName: String { format.id == "llama3" ? "ipython" : "tool" }

    /// Template path: `tools` for the Jinja context.
    var jinjaTools: Value { .array(format.templateTools(tools).map(\.jinja)) }
    var jinjaKwargs: [String: Value] { Dictionary(format.templateKwargs.map { ($0.key, $0.value.jinja) }, uniquingKeysWith: { $1 }) }
    func jinjaMessages(_ messages: [ChatMessage]) -> [Value] { messages.map { format.templateMessage($0).jinja } }

    /// Markup path: the tool section joins the system prompt, calls become text in the assistant content, results become the
    /// messages the family feeds back (consecutive results of one step share one message).
    func markupMessages(_ messages: [ChatMessage]) -> [ChatMessage] {
        var out: [ChatMessage] = []
        var names: [String: String] = [:]
        var lastWasResult = false
        for m in messages {
            switch m.role {
            case .assistant where !m.toolCalls.isEmpty || m.toolCallText != nil:
                for c in m.toolCalls { names[c.id] = c.name }
                var a = m
                if let raw = m.toolCallText { a.content = m.content + raw }
                else { a.content = ToolFormats.joinCalls(m.content, format.renderCalls(m.toolCalls), formatID: format.id) }
                a.toolCalls = []; a.toolCallText = nil
                out.append(a); lastWasResult = false
            case .tool:
                let r = ToolResult(callID: m.toolCallID ?? "", name: names[m.toolCallID ?? ""] ?? "", kind: .ok, text: m.content)
                let (role, text) = format.renderResult(r)
                if lastWasResult, let l = out.last, l.role == role {
                    out[out.count - 1].content = l.content + "\n" + text
                    out[out.count - 1].images += m.images
                } else {
                    out.append(ChatMessage(role: role, content: text, images: m.images, toolCallID: nil))
                }
                lastWasResult = true
            default:
                out.append(m); lastWasResult = false
            }
        }
        let block = format.systemBlock(tools)
        guard !block.isEmpty else { return out }
        if let i = out.firstIndex(where: { $0.role == .system }) {
            out[i].content = out[i].content.isEmpty ? block : out[i].content + "\n\n" + block
        } else {
            out.insert(ChatMessage(role: .system, content: block), at: 0)
        }
        return out
    }
}
