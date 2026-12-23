import Foundation

/// Llama 3.x: the reply is one JSON call `{"name": ..., "parameters": {...}}`; results go back in the `ipython` role. One
/// call per step. The tools stay in the system prompt (`tools_in_user_message: false`) so the cached prefix survives
/// history sliding; the date is fixed so the prompt is byte-stable across days.
struct Llama3ToolFormat: ToolFormat {
    var id: String { "llama3" }
    var maxParallelCalls: Int { 1 }
    let templateRendersTools: Bool
    let templateRendersCalls: Bool
    var resultsCarryImages: Bool { false }
    var callOpener: String { "{" }
    /// The date the template writes in the system prompt (`Today Date:`). It is the conversation's own date, fixed when the
    /// conversation starts, so the rendered prompt (and its cached prefix) stays byte-stable for the whole conversation.
    let date: String
    var templateKwargs: [ToolArg] {
        [ToolArg(key: "tools_in_user_message", value: .bool(false)), ToolArg(key: "date_string", value: .string(date))]
    }

    init(templateRendersTools: Bool = true, templateRendersCalls: Bool = true, date: String = Llama3ToolFormat.dateString()) {
        self.templateRendersTools = templateRendersTools; self.templateRendersCalls = templateRendersCalls; self.date = date
    }

    /// `26 Jul 2024`: the template's own `strftime_now("%d %b %Y")` form (English, UTC-independent: the device's calendar day).
    static func dateString(_ d: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "dd MMM yyyy"
        return f.string(from: d)
    }

    func systemBlock(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        return "You have access to the following functions. To call a function, please respond with JSON for a function call."
            + "Respond in the format {\"name\": function name, \"parameters\": dictionary of argument name and its value}."
            + "Do not use variables.\n\n"
            + tools.map { Self.indented($0.openAIFunction) }.joined(separator: "\n\n")
    }

    /// `tojson(indent=4)`.
    static func indented(_ v: ToolValue, _ level: Int = 0) -> String {
        let pad = String(repeating: " ", count: (level + 1) * 4), end = String(repeating: " ", count: level * 4)
        switch v {
        case .array(let a) where !a.isEmpty:
            return "[\n" + a.map { pad + indented($0, level + 1) }.joined(separator: ",\n") + "\n" + end + "]"
        case .object(let o) where !o.isEmpty:
            return "{\n" + o.map { pad + ToolJSON.quote($0.key) + ": " + indented($0.value, level + 1) }.joined(separator: ",\n") + "\n" + end + "}"
        default: return ToolJSON.dumps(v)
        }
    }

    func renderCalls(_ calls: [ToolCall]) -> String {
        calls.map { "{\"name\": \(ToolJSON.quote($0.name)), \"parameters\": \(ToolJSON.dumps($0.nativeArgs))}" }.joined(separator: "\n")
    }

    /// The template writes a result as JSON (`content | tojson`); the markup path does the same.
    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String) {
        (.tool, ToolJSON.quote(ToolFormats.resultText(result)))
    }

    func grammar(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        var g = ToolGrammar(style: .json)
        var alts: [String] = []
        for (i, t) in tools.enumerated() {
            let obj = g.jsonObject(tools: t, prefix: "t\(i)a")
            g.add("t\(i)", ToolGrammar.lit(ToolJSON.quote(t.name) + ", \"parameters\": ") + " " + obj)
            alts.append("t\(i)")
        }
        return g.render(root: ToolGrammar.lit("{\"name\": ") + " (" + alts.joined(separator: " | ") + ") " + ToolGrammar.lit("}"))
    }

    func makeParser(tools: [ToolSpec], thinking: ThinkingMode) -> any ToolCallStreamParser {
        BlockStreamParser(thinking: thinking, matchOpener: BlockStreamParser.llamaOpener(tools: tools),
                          findCloser: { BlockStreamParser.objectCloser($0) },
                          fallbackCloser: { BlockStreamParser.objectCloser($0, stringAware: false) }) { inner in
            LlamaCalls.parse("{" + inner + "}", tools: tools).map { [$0] }
        }
    }
}
