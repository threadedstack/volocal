import Foundation

/// Hermes JSON (Qwen3 and other ChatML models): `<tool_call>\n{"name": ..., "arguments": {...}}\n</tool_call>`; results in
/// `<tool_response>` blocks grouped in one user turn.
struct HermesToolFormat: ToolFormat {
    var id: String { "hermes" }
    var maxParallelCalls: Int { 4 }
    let templateRendersTools: Bool
    let templateRendersCalls: Bool
    var resultsCarryImages: Bool { true }
    var callOpener: String { "<tool_call>" }

    init(templateRendersTools: Bool = true, templateRendersCalls: Bool = true) {
        self.templateRendersTools = templateRendersTools; self.templateRendersCalls = templateRendersCalls
    }

    func systemBlock(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        return "# Tools\n\nYou may call one or more functions to assist with the user query.\n\nYou are provided with function signatures within <tools></tools> XML tags:\n<tools>"
            + ToolFormats.toolsJSON(tools).map { "\n" + $0 }.joined()
            + "\n</tools>\n\nFor each function call, return a json object with function name and arguments within <tool_call></tool_call> XML tags:\n<tool_call>\n{\"name\": <function-name>, \"arguments\": <args-json-object>}\n</tool_call>"
    }

    func renderCalls(_ calls: [ToolCall]) -> String {
        calls.map { "<tool_call>\n{\"name\": \(ToolJSON.quote($0.name)), \"arguments\": \(ToolJSON.dumps($0.nativeArgs))}\n</tool_call>" }
            .joined(separator: "\n")
    }

    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String) {
        (.user, "<tool_response>\n\(ToolFormats.resultText(result))\n</tool_response>")
    }

    func grammar(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        var g = ToolGrammar(style: .json)
        var alts: [String] = []
        for (i, t) in tools.enumerated() {
            let obj = g.jsonObject(tools: t, prefix: "t\(i)a")
            g.add("t\(i)", ToolGrammar.lit(ToolJSON.quote(t.name) + ", \"arguments\": ") + " " + obj)
            alts.append("t\(i)")
        }
        g.add("call", ToolGrammar.lit("<tool_call>\n{\"name\": ") + " (" + alts.joined(separator: " | ") + ") " + ToolGrammar.lit("}\n</tool_call>"))
        return g.render(root: maxParallelCalls > 1 ? "call (\"\\n\" call){0,\(maxParallelCalls - 1)}" : "call")
    }

    func makeParser(tools: [ToolSpec], thinking: ThinkingMode) -> any ToolCallStreamParser {
        BlockStreamParser(opener: callOpener, thinking: thinking,
                          findCloser: BlockStreamParser.quoteAwareCloser("</tool_call>", quotes: ["\""])) { inner in
            LlamaJSONStreamParser.parseCall(inner.trimmingCharacters(in: .whitespacesAndNewlines), tools: tools).map { [$0] }
        }
    }
}

extension ToolGrammar {
    /// `{"k": v, ...}` for a tool's arguments (JSON style): required fields always, optional ones optionally, in declared order.
    mutating func jsonObject(tools t: ToolSpec, prefix: String) -> String {
        let items = fieldItems(t, top: false) { f, v in ToolGrammar.lit(ToolJSON.quote(f.name) + ": ") + " " + v }
        let chain = fieldChain(prefix: prefix, items: items, separator: ToolGrammar.lit(", "))
        return ToolGrammar.lit("{") + " " + chain + " " + ToolGrammar.lit("}")
    }
}
