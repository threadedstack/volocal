import Foundation

private let logger = VLog.logger("tool")

/// Qwen3.5: `<tool_call><function=name><parameter=p>value</parameter></function></tool_call>`; results come back as
/// `<tool_response>` blocks grouped in one user turn. The model's template renders `tools` and `tool_calls` itself.
struct Qwen35ToolFormat: ToolFormat {
    var id: String { "qwen35" }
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
        return "# Tools\n\nYou have access to the following functions:\n\n<tools>"
            + ToolFormats.toolsJSON(tools).map { "\n" + $0 }.joined()
            + "\n</tools>"
            + "\n\nIf you choose to call a function ONLY reply in the following format with NO suffix:\n\n<tool_call>\n<function=example_function_name>\n<parameter=example_parameter_1>\nvalue_1\n</parameter>\n<parameter=example_parameter_2>\nThis is the value for the second parameter\nthat can span\nmultiple lines\n</parameter>\n</function>\n</tool_call>\n\n<IMPORTANT>\nReminder:\n- Function calls MUST follow the specified format: an inner <function=...></function> block must be nested within <tool_call></tool_call> XML tags\n- Required parameters MUST be specified\n- You may provide optional reasoning for your function call in natural language BEFORE the function call, but NOT after\n- If there is no function call available, answer the question like normal with your current knowledge and do not tell the user about function calls\n</IMPORTANT>"
    }

    func renderCalls(_ calls: [ToolCall]) -> String {
        calls.map { c in
            "<tool_call>\n<function=\(c.name)>\n"
                + c.nativeArgs.map { "<parameter=\($0.key)>\n\(ToolFormats.plain($0.value))\n</parameter>\n" }.joined()
                + "</function>\n</tool_call>"
        }.joined(separator: "\n")
    }

    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String) {
        (.user, "<tool_response>\n\(ToolFormats.resultText(result))\n</tool_response>")
    }

    func grammar(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        var g = ToolGrammar(style: .xml)
        var alts: [String] = []
        for (i, t) in tools.enumerated() {
            let items = g.fieldItems(t, top: true) { f, v in
                ToolGrammar.lit("<parameter=\(f.name)>\n") + " " + v + " " + ToolGrammar.lit("\n</parameter>\n")
            }
            let chain = g.fieldChain(prefix: "t\(i)a", items: items, separator: nil)
            g.add("t\(i)", ToolGrammar.lit("<function=\(t.name)>\n") + " " + chain + " " + ToolGrammar.lit("</function>"))
            alts.append("t\(i)")
        }
        g.add("call", ToolGrammar.lit("<tool_call>\n") + " (" + alts.joined(separator: " | ") + ") " + ToolGrammar.lit("\n</tool_call>"))
        return g.render(root: maxParallelCalls > 1 ? "call (\"\\n\" call){0,\(maxParallelCalls - 1)}" : "call")
    }

    func makeParser(tools: [ToolSpec], thinking: ThinkingMode) -> any ToolCallStreamParser {
        BlockStreamParser(opener: callOpener, closer: "</tool_call>", thinking: thinking) { inner in
            Self.parse(inner, tools: tools).map { [$0] }
        }
    }

    /// `<function=name>` + `<parameter=key>value</parameter>`... + `</function>`. A registered tool whose call is malformed or
    /// whose values do not fit the declared kinds gives a call with `invalidArguments`; anything else malformed gives nil.
    static func parse(_ inner: String, tools: [ToolSpec]) -> ToolCall? {
        func broken(_ reason: String) -> ToolCall? {
            ToolFormats.salvageName(inner, tools: tools).map { ToolFormats.invalid(name: $0, reason: reason, raw: inner) }
        }
        var s = Substring(inner.drop { $0.isWhitespace })
        guard s.hasPrefix("<function="), let gt = s.firstIndex(of: ">") else { return broken("the call is not in the <function=...> format") }
        let name = String(s[s.index(s.startIndex, offsetBy: 10)..<gt])
        guard !name.isEmpty else { return nil }
        s = s[s.index(after: gt)...]
        var args: [ToolArg] = []
        while true {
            s = s.drop { $0.isWhitespace }
            if s.hasPrefix("</function>") { s = s.dropFirst(11); break }
            guard s.hasPrefix("<parameter="), let g2 = s.firstIndex(of: ">") else { return broken("a parameter is malformed") }
            let key = String(s[s.index(s.startIndex, offsetBy: 11)..<g2])
            let rest = s[s.index(after: g2)...]
            guard let close = rest.range(of: "</parameter>") else { return broken("parameter \(key) is not closed") }
            var v = String(rest[..<close.lowerBound])
            if v.hasPrefix("\n") { v.removeFirst() }
            if v.hasSuffix("\n") { v.removeLast() }
            guard let typed = ToolFormats.typed(v, as: ToolFormats.kind(of: key, in: name, tools)) else {
                return ToolFormats.invalid(name: name, reason: "\(key): the value \(ToolJSON.quote(String(v.prefix(60)))) does not fit the declared type", raw: inner)
            }
            args.append(ToolArg(key: key, value: typed))
            s = rest[close.upperBound...]
        }
        guard s.allSatisfy(\.isWhitespace) else { return broken("text after </function>") }
        return ToolCall.make(name: name, args: args, tools: tools, raw: inner)
    }
}
