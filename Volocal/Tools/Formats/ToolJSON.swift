import Foundation
import Jinja

/// JSON and Python-literal text for tool calls (spec 4I): ordered parsing (the order the model wrote the arguments in is
/// kept) and byte-stable writing that matches what llama.cpp's `tojson` and the families' own templates write
/// (`", "` and `": "` separators, no ASCII escaping, floats with a decimal point).
enum ToolJSON {
    // MARK: Writing

    static func number(_ d: Double) -> String {
        guard d.isFinite else { return "null" }
        return d.description   // 2.0 -> "2.0", 1.5 -> "1.5", 1e22 -> "1e+22" (Python repr)
    }

    /// A JSON string literal.
    static func quote(_ s: String) -> String {
        var o = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": o += "\\\""
            case "\\": o += "\\\\"
            case "\n": o += "\\n"
            case "\r": o += "\\r"
            case "\t": o += "\\t"
            case "\u{08}": o += "\\b"
            case "\u{0C}": o += "\\f"
            default:
                if u.value < 0x20 { o += String(format: "\\u%04x", u.value) } else { o.unicodeScalars.append(u) }
            }
        }
        return o + "\""
    }

    /// `json.dumps` with the default separators and `ensure_ascii=False`.
    static func dumps(_ v: ToolValue) -> String {
        switch v {
        case .null: return "null"
        case .string(let s): return quote(s)
        case .int(let i): return String(i)
        case .number(let d): return number(d)
        case .bool(let b): return b ? "true" : "false"
        case .array(let a): return "[" + a.map(dumps).joined(separator: ", ") + "]"
        case .object(let o): return "{" + o.map { quote($0.key) + ": " + dumps($0.value) }.joined(separator: ", ") + "}"
        }
    }

    /// The members of an object written as a JSON object.
    static func dumps(_ args: [ToolArg]) -> String { dumps(.object(args)) }

    // MARK: Reading (ordered)

    /// Parses one complete JSON value (surrounding whitespace allowed). Nil when malformed.
    static func parse(_ text: String) -> ToolValue? {
        var r = Reader(Array(text.utf8))
        r.skipWS()
        guard let v = r.value() else { return nil }
        r.skipWS()
        return r.i == r.b.count ? v : nil
    }

    /// Reads JSON; also used for Python-style literals through `Reader(python: true)`.
    struct Reader {
        let b: [UInt8]
        var i = 0
        let python: Bool
        init(_ bytes: [UInt8], python: Bool = false) { b = bytes; self.python = python }

        mutating func skipWS() { while i < b.count, b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D || b[i] == 0x09 { i += 1 } }
        func peek() -> UInt8? { i < b.count ? b[i] : nil }
        mutating func eat(_ c: Character) -> Bool {
            guard let p = peek(), p == c.asciiValue else { return false }
            i += 1; return true
        }
        mutating func word(_ w: String) -> Bool {
            let u = Array(w.utf8)
            guard i + u.count <= b.count, Array(b[i..<(i + u.count)]) == u else { return false }
            // A keyword must not run into an identifier character.
            if i + u.count < b.count, Self.isIdent(b[i + u.count]) { return false }
            i += u.count; return true
        }
        static func isIdent(_ c: UInt8) -> Bool { (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F }

        mutating func value() -> ToolValue? {
            skipWS()
            guard let c = peek() else { return nil }
            switch c {
            case 0x7B: return object()
            case 0x5B: return array()
            case 0x22, 0x27:
                if c == 0x27 && !python { return nil }
                return string().map { .string($0) }
            default:
                if word("true") || (python && word("True")) { return .bool(true) }
                if word("false") || (python && word("False")) { return .bool(false) }
                if word("null") || (python && word("None")) { return .null }
                return numberValue()
            }
        }

        mutating func numberValue() -> ToolValue? {
            let start = i
            if peek() == 0x2D { i += 1 }
            var digits = 0
            while let c = peek(), c >= 0x30 && c <= 0x39 { i += 1; digits += 1 }
            guard digits > 0 else { i = start; return nil }
            var isInt = true
            if peek() == 0x2E { isInt = false; i += 1; while let c = peek(), c >= 0x30 && c <= 0x39 { i += 1 } }
            if peek() == 0x65 || peek() == 0x45 {
                isInt = false; i += 1
                if peek() == 0x2B || peek() == 0x2D { i += 1 }
                while let c = peek(), c >= 0x30 && c <= 0x39 { i += 1 }
            }
            let s = String(decoding: b[start..<i], as: UTF8.self)
            if isInt, let n = Int(s) { return .int(n) }
            guard let d = Double(s) else { i = start; return nil }
            return .number(d)
        }

        mutating func string() -> String? {
            guard let q = peek(), q == 0x22 || q == 0x27 else { return nil }
            i += 1
            var out: [UInt8] = []
            while i < b.count {
                let c = b[i]; i += 1
                if c == q { return String(decoding: out, as: UTF8.self) }
                if c != 0x5C { out.append(c); continue }
                guard i < b.count else { return nil }
                let e = b[i]; i += 1
                switch e {
                case 0x6E: out.append(0x0A)
                case 0x74: out.append(0x09)
                case 0x72: out.append(0x0D)
                case 0x62: out.append(0x08)
                case 0x66: out.append(0x0C)
                case 0x75:
                    guard var u = hex(4) else { return nil }
                    if u >= 0xD800 && u < 0xDC00, i + 1 < b.count, b[i] == 0x5C, b[i + 1] == 0x75 {
                        let save = i; i += 2
                        if let lo = hex(4), lo >= 0xDC00 && lo < 0xE000 { u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00) } else { i = save }
                    }
                    guard let sc = Unicode.Scalar(u) else { return nil }
                    out.append(contentsOf: Array(String(Character(sc)).utf8))
                case 0x78 where python:
                    guard let u = hex(2), let sc = Unicode.Scalar(u) else { return nil }
                    out.append(contentsOf: Array(String(Character(sc)).utf8))
                default: out.append(e)   // \" \\ \/ \'
                }
            }
            return nil
        }

        mutating func hex(_ n: Int) -> UInt32? {
            guard i + n <= b.count, let v = UInt32(String(decoding: b[i..<(i + n)], as: UTF8.self), radix: 16) else { return nil }
            i += n; return v
        }

        mutating func array() -> ToolValue? {
            guard eat("[") else { return nil }
            var items: [ToolValue] = []
            skipWS()
            if eat("]") { return .array(items) }
            while true {
                guard let v = value() else { return nil }
                items.append(v)
                skipWS()
                if eat(",") { skipWS(); if python, eat("]") { return .array(items) }; continue }
                if eat("]") { return .array(items) }
                return nil
            }
        }

        mutating func object() -> ToolValue? {
            guard eat("{") else { return nil }
            var members: [ToolArg] = []
            skipWS()
            if eat("}") { return .object(members) }
            while true {
                skipWS()
                guard let k = string() else { return nil }
                skipWS()
                guard eat(":"), let v = value() else { return nil }
                members.append(ToolArg(key: k, value: v))
                skipWS()
                if eat(",") { continue }
                if eat("}") { return .object(members) }
                return nil
            }
        }
    }

    // MARK: Python literals (LFM2, Gemma 3)

    /// LFM2.5's own rendering of an argument value (its chat template's `format_arg_value`): strings in single quotes,
    /// containers as JSON, everything else as Python `str()`.
    static func lfm2Literal(_ v: ToolValue) -> String {
        switch v {
        case .string(let s):
            return "'" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
                .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\r", with: "\\r") + "'"
        case .array, .object: return dumps(v)
        case .null: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .int(let i): return String(i)
        case .number(let d): return number(d)
        }
    }

    static func lfm2Call(_ name: String, _ args: [ToolArg]) -> String {
        name + "(" + args.map { $0.key + "=" + lfm2Literal($0.value) }.joined(separator: ", ") + ")"
    }

    /// A Python string literal with double quotes.
    static func pyQuote(_ s: String) -> String {
        var o = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": o += "\\\""
            case "\\": o += "\\\\"
            case "\n": o += "\\n"
            case "\r": o += "\\r"
            case "\t": o += "\\t"
            default:
                if u.value < 0x20 || u.value == 0x7F { o += String(format: "\\x%02x", u.value) } else { o.unicodeScalars.append(u) }
            }
        }
        return o + "\""
    }

    static func pyLiteral(_ v: ToolValue) -> String {
        switch v {
        case .null: return "None"
        case .string(let s): return pyQuote(s)
        case .int(let i): return String(i)
        case .number(let d): return d.isFinite ? number(d) : "None"
        case .bool(let b): return b ? "True" : "False"
        case .array(let a): return "[" + a.map(pyLiteral).joined(separator: ", ") + "]"
        case .object(let o): return "{" + o.map { pyQuote($0.key) + ": " + pyLiteral($0.value) }.joined(separator: ", ") + "}"
        }
    }

    /// `name(key=value, ...)` as the models write it.
    static func pyCall(_ name: String, _ args: [ToolArg]) -> String {
        name + "(" + args.map { $0.key + "=" + pyLiteral($0.value) }.joined(separator: ", ") + ")"
    }

    /// Parses `name(k=v, ...)` calls: one, several separated by commas, or a Python list of them. Nil when malformed.
    static func parsePyCalls(_ text: String) -> [(name: String, args: [ToolArg])]? {
        var r = Reader(Array(text.utf8), python: true)
        r.skipWS()
        let listed = r.eat("[")
        var out: [(String, [ToolArg])] = []
        while true {
            r.skipWS()
            if listed, out.count > 0, r.eat("]") { break }
            if listed, out.isEmpty, r.eat("]") { break }
            let s = r.i
            while let c = r.peek(), Reader.isIdent(c) || c == 0x2E { r.i += 1 }
            guard r.i > s else { return nil }
            let name = String(decoding: r.b[s..<r.i], as: UTF8.self)
            r.skipWS()
            guard r.eat("(") else { return nil }
            var args: [ToolArg] = []
            r.skipWS()
            if !r.eat(")") {
                while true {
                    r.skipWS()
                    let ks = r.i
                    while let c = r.peek(), Reader.isIdent(c) { r.i += 1 }
                    guard r.i > ks else { return nil }
                    let key = String(decoding: r.b[ks..<r.i], as: UTF8.self)
                    r.skipWS()
                    guard r.eat("="), let v = r.value() else { return nil }
                    args.append(ToolArg(key: key, value: v))
                    r.skipWS()
                    if r.eat(",") { r.skipWS(); if r.eat(")") { break }; continue }
                    if r.eat(")") { break }
                    return nil
                }
            }
            out.append((name, args))
            r.skipWS()
            if r.eat(",") { continue }
            if listed { guard r.eat("]") else { return nil } }
            break
        }
        r.skipWS()
        guard r.i == r.b.count, !out.isEmpty else { return nil }
        return out
    }
}

// MARK: Jinja bridge and schema JSON

extension ToolValue {
    /// The value as the template engine sees it (objects keep their order).
    var jinja: Value {
        switch self {
        case .null: return .null
        case .string(let s): return .string(s)
        case .int(let i): return .int(i)
        case .number(let d): return .double(d)
        case .bool(let b): return .boolean(b)
        case .array(let a): return .array(a.map(\.jinja))
        case .object(let o):
            var d = OrderedDictionary<ObjectKey, Value>(minimumCapacity: o.count)
            for m in o { d[.string(m.key)] = m.value.jinja }
            return .object(d)
        }
    }

    static func obj(_ pairs: KeyValuePairs<String, ToolValue>) -> ToolValue {
        .object(pairs.map { ToolArg(key: $0.key, value: $0.value) })
    }
}

extension ToolField.Kind {
    /// JSON-schema members for this kind, in the order the templates are rendered with (type, description, enum/items/properties).
    func schemaMembers(help: String) -> [ToolArg] {
        var m: [ToolArg] = []
        func put(_ k: String, _ v: ToolValue) { m.append(ToolArg(key: k, value: v)) }
        switch self {
        case .string: put("type", .string("string"))
        case .int: put("type", .string("integer"))
        case .number: put("type", .string("number"))
        case .bool: put("type", .string("boolean"))
        case .enum(let cases): put("type", .string("string")); if !help.isEmpty { put("description", .string(help)) }; put("enum", .array(cases.map { .string($0) })); return m
        case .array(let k):
            put("type", .string("array")); if !help.isEmpty { put("description", .string(help)) }
            put("items", .object(k.schemaMembers(help: ""))); return m
        case .object(let fields):
            put("type", .string("object")); if !help.isEmpty { put("description", .string(help)) }
            put("properties", .object(fields.map { ToolArg(key: $0.name, value: .object($0.kind.schemaMembers(help: $0.help))) }))
            put("required", .array(fields.filter(\.required).map { .string($0.name) })); return m
        }
        if !help.isEmpty { put("description", .string(help)) }
        return m
    }
}

extension ToolSchema {
    /// The fields as the model writes them: declared fields, then `body` (a string) when the tool has one.
    var nativeFields: [ToolField] {
        fields + (bodyHelp.map { [ToolField(name: "body", kind: .string, help: $0, required: true)] } ?? [])
    }
}

extension ToolSpec {
    /// OpenAI function definition: `{type:function, function:{name, description, parameters:{type, properties, required}}}`.
    var openAIFunction: ToolValue {
        let f = schema.nativeFields
        let params = ToolValue.obj([
            "type": .string("object"),
            "properties": .object(f.map { ToolArg(key: $0.name, value: .object($0.kind.schemaMembers(help: $0.help))) }),
            "required": .array(f.filter(\.required).map { .string($0.name) }),
        ])
        return .obj(["type": .string("function"),
                     "function": .obj(["name": .string(name), "description": .string(description), "parameters": params])])
    }
}

extension ToolCall {
    /// The arguments as the model writes them: the written ones, then `body` when the call has one.
    var nativeArgs: [ToolArg] { args + (body.map { [ToolArg(key: "body", value: .string($0))] } ?? []) }

    /// A call from parsed arguments: a `body` argument of a tool that has one becomes `body`. Arguments that do not fit the
    /// registered tool's schema give a call with `invalidArguments` (never a silently mistyped call).
    static func make(name: String, args: [ToolArg], tools: [ToolSpec], id: String? = nil, raw: String? = nil) -> ToolCall {
        var args = args
        var body: String?
        if let spec = tools.first(where: { $0.name == name }) {
            if let p = ToolFormats.problem(args, tool: spec) {
                return ToolFormats.invalid(name: name, reason: p, raw: raw ?? ToolJSON.dumps(args), id: id)
            }
            if spec.schema.hasBody, let i = args.firstIndex(where: { $0.key == "body" }), case .string(let s) = args[i].value {
                body = s; args.remove(at: i)
            }
        }
        guard let id else { return ToolCall(name: name, args: args, body: body) }
        return ToolCall(id: id, name: name, args: args, body: body)
    }
}
