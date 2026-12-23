import Foundation

/// Gemma 3 has no tool tokens and its template no tool section. Google's own convention (google-gemini/gemma-cookbook,
/// `Gemma/[Gemma_3]Function_Calling_with_HF.ipynb`; also Phil Schmid's Gemma 3 function-calling example): the instructions and
/// the Python signatures of the available methods go in the system prompt (which the template folds into the first user turn),
/// the model wraps a call in a fenced `tool_code` block (`convert(amount=200000.0, currency="USD", new_currency="EUR")`), and
/// the app returns the result in a fenced `tool_output` block as the next user turn. One call per step. The Gemma 3 pages that
/// documented this on ai.google.dev have been removed (Google now documents FunctionGemma and Gemma 4 formats instead).
struct Gemma3ToolFormat: ToolFormat {
    var id: String { "gemma3" }
    var maxParallelCalls: Int { 1 }
    var templateRendersTools: Bool { false }
    var templateRendersCalls: Bool { false }
    var resultsCarryImages: Bool { true }
    var callOpener: String { "```tool_code" }

    func systemBlock(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        return "At each turn, if you decide to invoke any of the function(s), it should be wrapped with ```tool_code```. "
            + "The python methods described below are imported and available, you can only use defined methods. "
            + "The generated code should be readable and efficient. The response to a method will be wrapped in ```tool_output``` "
            + "use it to call more tools or generate a helpful, friendly response. "
            + "When using a ```tool_code``` think step by step why and how it should be used.\n\n"
            + "The following Python methods are available:\n```python\n"
            + tools.map(Self.signature).joined(separator: "\n\n") + "\n```"
    }

    /// `def name(a: str, b: int = None):` with a docstring listing the arguments.
    static func signature(_ t: ToolSpec) -> String {
        let fields = t.schema.nativeFields
        let params = fields.map { "\($0.name): \(pyType($0.kind))" + ($0.required ? "" : " = None") }.joined(separator: ", ")
        var s = "def \(t.name)(\(params)):\n  \"\"\"\(t.description)"
        if !fields.isEmpty {
            s += "\n\n  Args:\n" + fields.map { f in
                "      \(f.name): " + (f.help.isEmpty ? pyType(f.kind) : f.help)
                    + { if case .enum(let c) = f.kind { return " (one of " + c.joined(separator: ", ") + ")" } else { return "" } }()
            }.joined(separator: "\n")
        }
        return s + "\n  \"\"\""
    }

    static func pyType(_ k: ToolField.Kind) -> String {
        switch k {
        case .string, .enum: return "str"
        case .int: return "int"
        case .number: return "float"
        case .bool: return "bool"
        case .array: return "list"
        case .object: return "dict"
        }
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
        BlockStreamParser(opener: callOpener, closer: "```", quotes: ["\"", "'"], thinking: thinking) { inner in
            ToolFormats.pythonCalls(inner, tools: tools)
        }
    }
}
