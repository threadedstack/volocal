import Foundation

/// LFM2 / LFM2.5: `<|tool_call_start|>[name(arg="value"), ...]<|tool_call_end|>`, results in the `tool` role. The template
/// renders the tool list but ignores `tool_calls`, so past calls go into the content as this text.
struct LFM2ToolFormat: ToolFormat {
    var id: String { "lfm2" }
    var maxParallelCalls: Int { 4 }
    let templateRendersTools: Bool
    var templateRendersCalls: Bool { false }
    var resultsCarryImages: Bool { false }
    var callOpener: String { "<|tool_call_start|>" }

    init(templateRendersTools: Bool = true) { self.templateRendersTools = templateRendersTools }

    func systemBlock(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        return "List of tools: [" + ToolFormats.toolsJSON(tools).joined(separator: ", ") + "]"
    }

    func renderCalls(_ calls: [ToolCall]) -> String {
        "<|tool_call_start|>[" + calls.map { ToolJSON.pyCall($0.name, $0.nativeArgs) }.joined(separator: ", ") + "]<|tool_call_end|>"
    }

    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String) { (.tool, ToolFormats.resultText(result)) }

    func grammar(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        var g = ToolGrammar(style: .python)
        let call = g.pythonCalls(tools)
        return g.render(root: ToolGrammar.lit("<|tool_call_start|>[") + " " + call
            + (maxParallelCalls > 1 ? " (" + ToolGrammar.lit(", ") + " " + call + "){0,\(maxParallelCalls - 1)} " : " ")
            + ToolGrammar.lit("]<|tool_call_end|>"))
    }

    func makeParser(tools: [ToolSpec], thinking: ThinkingMode) -> any ToolCallStreamParser {
        BlockStreamParser(opener: callOpener, thinking: thinking,
                          findCloser: BlockStreamParser.quoteAwareCloser("<|tool_call_end|>", quotes: ["\"", "'"])) { inner in
            ToolJSON.parsePyCalls(inner).map { $0.map { ToolCall.make(name: $0.name, args: $0.args, tools: tools) } }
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
