import Foundation

/// LFM2 / LFM2.5: `<|tool_call_start|>[name(arg='value'), ...]<|tool_call_end|>`, results in the `tool` role.
/// Source: LiquidAI's tool-use documentation (https://docs.liquid.ai/lfm/key-concepts/tool-use): Pythonic calls between
/// `<|tool_call_start|>` and `<|tool_call_end|>`, results as `tool` role messages; and LFM2.5's own chat template
/// (huggingface.co/LiquidAI/LFM2.5-1.2B-Instruct, `chat_template.jinja`, `render_tool_calls` / `format_arg_value`), which writes
/// strings in single quotes and containers as JSON. Older GGUF templates render the tool list but ignore `tool_calls`; then
/// the calls go into the content as the same text. The parser accepts both quote styles (the docs show double quotes).
struct LFM2ToolFormat: ToolFormat {
    var id: String { "lfm2" }
    var maxParallelCalls: Int { 4 }
    let templateRendersTools: Bool
    let templateRendersCalls: Bool
    var resultsCarryImages: Bool { false }
    var callOpener: String { "<|tool_call_start|>" }

    init(templateRendersTools: Bool = true, templateRendersCalls: Bool = false) {
        self.templateRendersTools = templateRendersTools; self.templateRendersCalls = templateRendersCalls
    }

    func systemBlock(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        return "List of tools: [" + ToolFormats.toolsJSON(tools).joined(separator: ", ") + "]"
    }

    func renderCalls(_ calls: [ToolCall]) -> String {
        "<|tool_call_start|>[" + calls.map { ToolJSON.lfm2Call($0.name, $0.nativeArgs) }.joined(separator: ", ") + "]<|tool_call_end|>"
    }

    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String) { (.tool, ToolFormats.resultText(result)) }

    func grammar(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        var g = ToolGrammar(style: .python, lfm2: true)
        let call = g.pythonCalls(tools)
        return g.render(root: ToolGrammar.lit("<|tool_call_start|>[") + " " + call
            + (maxParallelCalls > 1 ? " (" + ToolGrammar.lit(", ") + " " + call + "){0,\(maxParallelCalls - 1)} " : " ")
            + ToolGrammar.lit("]<|tool_call_end|>"))
    }

    func makeParser(tools: [ToolSpec], thinking: ThinkingMode) -> any ToolCallStreamParser {
        BlockStreamParser(opener: callOpener, closer: "<|tool_call_end|>", quotes: ["\"", "'"], thinking: thinking) { inner in
            // The block is `[call, call]`.
            ToolFormats.pythonCalls(inner, tools: tools)
        }
    }
}

extension ToolGrammar {
    /// Rule for one `name(key=value, ...)` call of any tool (Python style).
    mutating func pythonCalls(_ tools: [ToolSpec]) -> String {
        var alts: [String] = []
        for (i, t) in tools.enumerated() {
            let items = fieldItems(t, top: false) { f, v in ToolGrammar.lit(f.name + "=") + " " + v }
            let chain = fieldChain(prefix: "t\(i)a", items: items, separator: ToolGrammar.lit(", "))
            add("t\(i)", ToolGrammar.lit(t.name + "(") + " " + chain + " " + ToolGrammar.lit(")"))
            alts.append("t\(i)")
        }
        add("pycall", alts.joined(separator: " | "))
        return "pycall"
    }
}
