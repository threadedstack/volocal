import Foundation

/// Builds the GBNF a format hands llama.cpp (spec 4I: valid call syntax, the enabled tool names, schema-valid arguments;
/// body and string values stay free text). Rules are named and shared; the root is one call block, opener included.
struct ToolGrammar {
    /// How argument values are written.
    enum Style {
        /// JSON (Hermes, Llama 3, array/object values of Qwen3.5): strings in double quotes with JSON escapes.
        case json
        /// Python literals (LFM2, Gemma 3): double-quoted strings, `True`/`False`.
        case python
        /// Qwen3.5 parameter text: scalars unquoted, arrays/objects JSON.
        case xml
    }

    private var rules: [(String, String)] = []
    private var names: Set<String> = []
    private var uid = 0
    private(set) var style: Style
    /// LFM2: strings in either quote style, containers as JSON (what its template writes).
    let lfm2: Bool

    init(style: Style, lfm2: Bool = false) { self.style = style; self.lfm2 = lfm2 }

    mutating func add(_ name: String, _ body: String) {
        guard names.insert(name).inserted else { return }
        rules.append((name, body))
    }

    func render(root: String) -> String {
        ("root ::= " + root + "\n") + rules.map { "\($0.0) ::= \($0.1)" }.joined(separator: "\n") + "\n"
    }

    // MARK: Literals

    /// A GBNF string literal.
    static func lit(_ s: String) -> String {
        var o = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": o += "\\\""
            case "\\": o += "\\\\"
            case "\n": o += "\\n"
            case "\r": o += "\\r"
            case "\t": o += "\\t"
            default:
                if u.value < 0x20 || u.value == 0x7F { o += String(format: "\\x%02X", u.value) } else { o.unicodeScalars.append(u) }
            }
        }
        return o + "\""
    }

    /// Rule-name-safe form of a tool or field name.
    static func ident(_ s: String) -> String {
        let t = String(s.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        return t.isEmpty ? "x" : t
    }

    // MARK: Scalars

    mutating func scalars() {
        add("int", "\"-\"? [0-9]+")
        add("num", "\"-\"? [0-9]+ (\".\" [0-9]+)? ([eE] [-+]? [0-9]+)?")
        add("jstr", "\"\\\"\" ([^\"\\\\\\x00-\\x1F] | \"\\\\\" ([\"\\\\/bfnrt] | \"u\" [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F]))* \"\\\"\"")
        add("pystr", "\"\\\"\" ([^\"\\\\\\x00-\\x1F\\x7F] | \"\\\\\" ([\"\\\\ntr] | \"x\" [0-9a-fA-F] [0-9a-fA-F]))* \"\\\"\"" + (lfm2 ? " | \"'\" ([^'\\\\\\x00-\\x1F\\x7F] | \"\\\\\" ['\\\\nrt])* \"'\"" : ""))
    }

    /// Free text that never contains `closer` (which must begin with `<` and contain no other `<`): a small state
    /// machine over the closer's prefix, so code with `</div>` is fine but `</parameter>` ends the value.
    mutating func textUntil(_ closer: String, name: String) {
        let c = Array(closer)
        precondition(c.first == "<" && !c.dropFirst().contains("<"))
        add(name + "0", "[^<] \(name)0 | \"<\" \(name)1 | \"\"")
        for k in 1..<c.count {
            let next = String(c[k])
            var alts = ["[^<\(Self.cls(next))] \(name)0", "\"<\" \(name)1"]
            if k + 1 < c.count { alts.append("\(Self.lit(next)) \(name)\(k + 1)") }
            alts.append("\"\"")
            add(name + "\(k)", alts.joined(separator: " | "))
        }
    }

    private static func cls(_ ch: String) -> String { ch == "\\" || ch == "]" || ch == "^" || ch == "-" ? "\\" + ch : ch }

    // MARK: Values

    /// Rule name for a value of `kind` in this style (adds the rules).
    mutating func value(_ kind: ToolField.Kind, top: Bool = false) -> String {
        scalars()
        switch kind {
        case .string:
            switch style {
            case .json: return "jstr"
            case .python: return "pystr"
            case .xml:
                guard top else { return "jstr" }
                textUntil("</parameter>", name: "xtext")
                return "xtext0"
            }
        case .int: return "int"
        case .number: return "num"
        case .bool:
            switch style {
            case .json: add("jbool", "\"true\" | \"false\""); return "jbool"
            case .python: add("pybool", "\"True\" | \"False\""); return "pybool"
            case .xml: if top { add("xbool", "\"True\" | \"False\" | \"true\" | \"false\""); return "xbool" }
                       add("jbool", "\"true\" | \"false\""); return "jbool"
            }
        case .enum(let cases):
            let raw = style == .xml && top
            let name = "enum-" + String(cases.map { Self.ident($0) }.joined(separator: "-").prefix(60)) + "-\(cases.count)" + (raw ? "-raw" : "")
            let st = style
            let q: (String) -> String = { raw ? $0 : (st == .python ? ToolJSON.pyQuote($0) : ToolJSON.quote($0)) }
            var alts = cases.map { Self.lit(q($0)) }
            if lfm2 && st == .python { alts += cases.map { Self.lit(ToolJSON.lfm2Literal(.string($0))) } }
            add(name, alts.joined(separator: " | "))
            return name
        case .array(let k):
            let saved = style
            if lfm2 && style == .python { style = .json }
            defer { style = saved }
            let inner = value(k)
            let name = "arr-" + inner
            add(name, "\"[\" (\(inner) (\", \" \(inner))*)? \"]\"")
            return name
        case .object(let fields):
            let saved = style
            if lfm2 && style == .python { style = .json }
            defer { style = saved }
            uid += 1
            let rule = "obj\(uid)"
            let items = fields.map { f -> (String, Bool) in
                let v = value(f.kind)
                let key = style == .python ? ToolJSON.pyQuote(f.name) : ToolJSON.quote(f.name)
                return (Self.lit(key + ": ") + " " + v, f.required)
            }
            let chain = fieldChain(prefix: rule, items: items, separator: Self.lit(", "))
            add(rule, "\"{\" \(chain) \"}\"")
            return rule
        }
    }

    /// A sequence of fields in declared order: required ones always, optional ones optionally, separated by `separator`.
    /// (`n<i>`: nothing written yet; `c<i>`: something already written, so a separator precedes the next field.)
    mutating func fieldChain(prefix: String, items: [(String, Bool)], separator: String?) -> String {
        let n = items.count
        guard n > 0 else { return "\"\"" }
        add("\(prefix)-n\(n)", "\"\"")
        add("\(prefix)-c\(n)", "\"\"")
        for i in stride(from: n - 1, through: 0, by: -1) {
            let (field, required) = items[i]
            let sep = separator.map { $0 + " " } ?? ""
            if required {
                add("\(prefix)-n\(i)", "\(field) \(prefix)-c\(i + 1)")
                add("\(prefix)-c\(i)", "\(sep)\(field) \(prefix)-c\(i + 1)")
            } else {
                add("\(prefix)-n\(i)", "\(field) \(prefix)-c\(i + 1) | \(prefix)-n\(i + 1)")
                add("\(prefix)-c\(i)", "\(sep)\(field) \(prefix)-c\(i + 1) | \(prefix)-c\(i + 1)")
            }
        }
        return "\(prefix)-n0"
    }
}
