import Foundation
import CryptoKit

/// The fallback for templates of unknown families that have no native tool format: `[call:name key=value key2="two words"]`,
/// and for a tool with a body a header `end=MARKER]` and the body on the following lines up to a line that is exactly
/// MARKER. The marker is derived from the call id, so a rendered history is byte-stable.
struct CompactToolFormat: ToolFormat {
    var id: String { "compact" }
    var maxParallelCalls: Int { 4 }
    var templateRendersTools: Bool { false }
    var templateRendersCalls: Bool { false }
    var resultsCarryImages: Bool { false }
    var callOpener: String { "[call:" }

    func systemBlock(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        var s = "Tools you may use. To use one, write a call: [call:NAME key=value key2=\"value with spaces\"]. After the tool answers, reply normally. Tools:\n"
        for t in tools {
            var line = "- \(t.name)"
            let args = t.schema.fields.map { "\($0.name)=<\(Self.describe($0.kind))>" }
            if !args.isEmpty { line += " " + args.joined(separator: " ") }
            if t.schema.hasBody { line += " end=<MARKER>" }
            line += ": \(t.description)"
            if let b = t.schema.bodyHelp { line += " (\(b); the body goes on the lines after the call and ends with a line that is exactly MARKER; pick any unusual MARKER)" }
            s += line + "\n"
        }
        return s
    }

    static func describe(_ k: ToolField.Kind) -> String {
        switch k {
        case .string: return "text"
        case .int: return "integer"
        case .number: return "number"
        case .bool: return "true|false"
        case .enum(let c): return c.joined(separator: "|")
        case .array: return "JSON array"
        case .object: return "JSON object"
        }
    }

    static func marker(for call: ToolCall) -> String {
        "END" + SHA256.hash(data: Data(call.id.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static func value(_ v: ToolValue) -> String {
        let t = ToolFormats.plain(v)
        let v2: String
        if case .bool(let b) = v { v2 = b ? "true" : "false" } else { v2 = t }
        let needs = v2.isEmpty || v2.contains(where: { $0 == " " || $0 == "\"" || $0 == "]" || $0 == "\\" || $0 == "\t" || $0 == "\n" })
        return needs ? "\"" + v2.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n") + "\"" : v2
    }

    func renderCalls(_ calls: [ToolCall]) -> String {
        calls.map { c in
            var s = "[call:\(c.name)" + c.args.map { " \($0.key)=\(Self.value($0.value))" }.joined()
            guard let b = c.body else { return s + "]" }
            let m = Self.marker(for: c)
            s += " end=\(m)]\n\(b)\n\(m)"
            return s
        }.joined(separator: "\n")
    }

    func renderResult(_ result: ToolResult) -> (role: ChatMessage.Role, text: String) {
        (.user, "[result:\(result.name)] \(ToolFormats.resultText(result))")
    }

    func grammar(_ tools: [ToolSpec]) -> String {
        guard !tools.isEmpty else { return "" }
        var g = ToolGrammar(style: .json)
        g.add("cval", "[^ \\t\\n\\]\"\\\\]+ | \"\\\"\" ([^\"\\\\] | \"\\\\\" [\"\\\\n])* \"\\\"\"")
        var alts: [String] = []
        for (i, t) in tools.enumerated() {
            let items = t.schema.fields.map { (ToolGrammar.lit(" \($0.name)=") + " cval", $0.required) }
            let chain = g.fieldChain(prefix: "t\(i)a", items: items, separator: nil)
            let tail = t.schema.hasBody ? ToolGrammar.lit(" end=") + " [A-Za-z0-9]+ " + ToolGrammar.lit("]\n") + " [^\\x00]*" : ToolGrammar.lit("]")
            g.add("t\(i)", ToolGrammar.lit(t.name) + " " + chain + " " + tail)
            alts.append("t\(i)")
        }
        g.add("call", ToolGrammar.lit("[call:") + " (" + alts.joined(separator: " | ") + ")")
        return g.render(root: "call (" + ToolGrammar.lit("\n") + " call){0,\(maxParallelCalls - 1)}")
    }

    func makeParser(tools: [ToolSpec], thinking: ThinkingMode) -> any ToolCallStreamParser {
        BlockStreamParser(thinking: thinking, matchOpener: BlockStreamParser.literal(callOpener), findCloser: Self.findEnd,
                          fallbackCloser: { $0.range(of: "]") }) { inner in
            Self.parse(inner, tools: tools).map { [$0] }
        }
    }

    /// The end of one call after `[call:`: the `]` closing the header, or for a call with `end=MARKER` the marker line.
    static func findEnd(_ s: String) -> Range<String.Index>? {
        var i = s.startIndex
        var inQuote = false, escaped = false
        while i < s.endIndex {
            let c = s[i]
            if inQuote { if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inQuote = false } }
            else if c == "\"" { inQuote = true }
            else if c == "]" {
                let header = String(s[..<i])
                guard let m = endMarker(header) else { return i..<s.index(after: i) }
                // The body starts after "]\n" and ends before the first line that is exactly the marker.
                var j = s.index(after: i)
                if j < s.endIndex, s[j] == "\n" { j = s.index(after: j) }
                var line = j
                while line <= s.endIndex {
                    let eol = s[line...].firstIndex(of: "\n") ?? s.endIndex
                    if s[line..<eol].trimmingCharacters(in: .whitespaces) == m, line > j || line == j {
                        // Only a complete line counts; the closer includes the newline before the marker.
                        let from = line > j ? s.index(before: line) : line
                        return from..<eol
                    }
                    if eol == s.endIndex { return nil }
                    line = s.index(after: eol)
                }
                return nil
            }
            i = s.index(after: i)
        }
        return nil
    }

    private static func endMarker(_ header: String) -> String? {
        guard let r = header.range(of: " end=", options: .backwards) else { return nil }
        let m = header[r.upperBound...].prefix { !$0.isWhitespace }
        return m.isEmpty ? nil : String(m)
    }

    /// `name key=value ...]` plus an optional body -> call.
    static func parse(_ inner: String, tools: [ToolSpec]) -> ToolCall? {
        let close = headerEnd(inner)
        let header = close.map { String(inner[..<$0]) } ?? inner
        var body: String?
        if endMarker(header) != nil, let close {
            var b = String(inner[inner.index(after: close)...])
            if b.hasPrefix("\n") { b.removeFirst() }
            body = b
        }
        var chars = Substring(header)
        func skipWS() { while chars.first == " " || chars.first == "\t" { chars = chars.dropFirst() } }
        skipWS()
        var name = ""
        while let c = chars.first, c.isLetter || c.isNumber || c == "_" || c == "-" { name.append(c); chars = chars.dropFirst() }
        guard !name.isEmpty else { return nil }
        var args: [ToolArg] = []
        while true {
            skipWS()
            var key = ""
            while let c = chars.first, c.isLetter || c.isNumber || c == "_" || c == "-" { key.append(c); chars = chars.dropFirst() }
            guard !key.isEmpty, chars.first == "=" else { break }
            chars = chars.dropFirst()
            var val = ""
            if chars.first == "\"" {
                chars = chars.dropFirst()
                while let c = chars.first {
                    chars = chars.dropFirst()
                    if c == "\\", let n = chars.first {
                        chars = chars.dropFirst()
                        val.append(n == "n" ? "\n" : n)
                    } else if c == "\"" { break } else { val.append(c) }
                }
            } else {
                while let c = chars.first, c != " ", c != "\t" { val.append(c); chars = chars.dropFirst() }
            }
            if key == "end" { continue }
            guard let typed = ToolFormats.typed(val, as: ToolFormats.kind(of: key, in: name, tools)) else {
                return ToolFormats.invalid(name: name, reason: "\(key): the value \(ToolJSON.quote(String(val.prefix(60)))) does not fit the declared type", raw: inner)
            }
            args.append(ToolArg(key: key, value: typed))
        }
        if let body { args.append(ToolArg(key: "body", value: .string(body))) }
        return ToolCall.make(name: name, args: args, tools: tools, raw: inner)
    }

    private static func headerEnd(_ s: String) -> String.Index? {
        var inQuote = false, escaped = false
        for i in s.indices {
            let c = s[i]
            if inQuote { if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inQuote = false } }
            else if c == "\"" { inQuote = true } else if c == "]" { return i }
        }
        return nil
    }
}
