import Foundation

/// Gemma 3 has no tool tokens and its template no tool section. Google's documented convention is used: the model writes a
/// fenced `tool_code` block with a Python-style call, and the result comes back as a fenced `tool_output` block in a user
/// turn (the template folds the system prompt into the first user turn itself). One call per step.
struct Gemma3ToolFormat: ToolFormat {
    var id: String { "gemma3" }
    var maxParallelCalls: Int { 1 }
    var templateRendersTools: Bool { false }
    var templateRendersCalls: Bool { false }
    var resultsCarryImages: Bool { true }
    var callOpener: String { "```tool_code" }

    func systemBlock(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        return "You have access to functions. If you decide to invoke any of the function(s), you MUST put it in the format of\n"
            + "```tool_code\nfunction_name(parameter_name=value, other_parameter=value)\n```\n"
            + "You SHOULD NOT include any other text in the response if you call a function. Write values as Python literals: strings in double quotes, True, False, None, lists and dicts. "
            + "The result comes back in a ```tool_output block; then answer the user.\n\n"
            + "Functions:\n" + ToolFormats.toolsJSON(tools).joined(separator: "\n")
    }

    func renderCalls(_ calls: [ToolCall]) -> String {
        "```tool_code\n" + calls.map { ToolJSON.pyCall($0.name, $0.nativeArgs) }.joined(separator: "\n") + "\n```"
    }

    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String) {
        (.user, "```tool_output\n\(ToolFormats.resultText(result))\n```")
    }

    func grammar(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        var g = ToolGrammar(style: .python)
        let call = g.pythonCalls(tools)
        return g.render(root: ToolGrammar.lit("```tool_code\n") + " " + call + " " + ToolGrammar.lit("\n```"))
    }

    func makeParser(tools: [ToolSpec], thinking: ThinkingMode) -> any ToolCallStreamParser {
        BlockStreamParser(opener: callOpener, thinking: thinking,
                          findCloser: BlockStreamParser.quoteAwareCloser("```", quotes: ["\"", "'"])) { inner in
            ToolJSON.parsePyCalls(inner).map { $0.map { ToolCall.make(name: $0.name, args: $0.args, tools: tools) } }
        }
    }
}
