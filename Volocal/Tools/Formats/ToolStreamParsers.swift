import Foundation

private let logger = VLog.logger("tool")

/// Tracks whether the reply is inside a `<think>` block (spec 4I: with thinking on, reasoning precedes calls, and a call
/// written inside the reasoning ends it).
struct ReasoningTracker {
    private(set) var open: Bool
    private var tail = ""
    init(thinking: ThinkingMode) { open = thinking == .on }

    mutating func note(_ text: String) {
        let s = tail + text
        let o = s.range(of: "<think>", options: .backwards)?.lowerBound
        let c = s.range(of: "</think>", options: .backwards)?.lowerBound
        switch (o, c) {
        case (nil, nil): break
        case (let o?, nil): _ = o; open = true
        case (nil, _?): open = false
        case (let o?, let c?): open = o > c
        }
        tail = String(s.suffix(8))
    }
    mutating func close() { open = false; tail = "" }
}

/// Splits one streamed reply into text and calls for families whose calls sit between an opener and a closer
/// (Qwen `<tool_call>`, Hermes `<tool_call>`, LFM2 `<|tool_call_start|>`, Gemma 3 ```` ```tool_code ````).
/// Anything that may still become an opener is held back; a call is reported only when complete; a malformed or
/// unfinished call is dropped (logged), never emitted as text.
struct BlockStreamParser: ToolCallStreamParser {
    let opener: String
    /// Finds the end of a call in the text after the opener (the closer's range), nil while it has not arrived.
    let findCloser: (String) -> Range<String.Index>?
    /// The text between opener and closer -> the calls in it; nil = malformed.
    let parseBlock: (String) -> [ToolCall]?
    private var buf = ""
    private var inBlock = false
    private var afterCall = false
    private var reasoning: ReasoningTracker
    private(set) var dropped = 0

    init(opener: String, thinking: ThinkingMode, findCloser: @escaping (String) -> Range<String.Index>?,
         parseBlock: @escaping (String) -> [ToolCall]?) {
        self.opener = opener; self.findCloser = findCloser; self.parseBlock = parseBlock
        reasoning = ReasoningTracker(thinking: thinking)
    }

    /// The reply is currently inside reasoning.
    var inReasoning: Bool { reasoning.open }

    mutating func feed(_ chunk: String) -> [ToolParseEvent] {
        buf += chunk
        return drain(final: false)
    }

    mutating func finish() -> [ToolParseEvent] {
        var out = drain(final: true)
        if inBlock {
            logger.warning("[tool] unfinished call dropped (\(buf.count) chars)")
            dropped += 1; buf = ""; inBlock = false
        } else if !buf.isEmpty {
            out += text(buf); buf = ""
        }
        return out
    }

    private mutating func text(_ s: String) -> [ToolParseEvent] {
        var s = s
        if afterCall {
            s = String(s.drop { $0.isWhitespace })
            if s.isEmpty { return [] }
            afterCall = false
        }
        reasoning.note(s)
        return [.text(s)]
    }

    private mutating func drain(final: Bool) -> [ToolParseEvent] {
        var out: [ToolParseEvent] = []
        while !buf.isEmpty {
            if !inBlock {
                if let r = buf.range(of: opener) {
                    let before = String(buf[..<r.lowerBound])
                    if !before.isEmpty { out += text(before) }
                    buf = String(buf[r.upperBound...])
                    inBlock = true
                    if reasoning.open { out.append(.text("</think>")); reasoning.close() }
                    continue
                }
                let hold = Self.heldPrefix(buf, of: opener)
                let cut = buf.index(buf.endIndex, offsetBy: -hold)
                let emit = String(buf[..<cut])
                if !emit.isEmpty { out += text(emit) }
                buf = String(buf[cut...])
                break
            }
            guard let r = findCloser(buf) else { break }
            let inner = String(buf[..<r.lowerBound])
            buf = String(buf[r.upperBound...])
            inBlock = false
            if let calls = parseBlock(inner), !calls.isEmpty {
                out += calls.map { .call($0) }
                afterCall = true
            } else {
                logger.warning("[tool] malformed call dropped: \(inner.prefix(80).debugDescription)")
                dropped += 1
                afterCall = true
            }
        }
        _ = final
        return out
    }

    /// Length (in characters) of the longest suffix of `s` that is a proper prefix of `opener`.
    static func heldPrefix(_ s: String, of opener: String) -> Int {
        var k = min(opener.count - 1, s.count)
        while k > 0 {
            if s.hasSuffix(opener.prefix(k)) { return k }
            k -= 1
        }
        return 0
    }

    /// Closer search that ignores text inside quoted strings (a code body may contain the closer): `quotes` are the
    /// string delimiters of the call syntax; backslash escapes.
    static func quoteAwareCloser(_ closer: String, quotes: Set<Character>) -> (String) -> Range<String.Index>? {
        { s in
            var i = s.startIndex
            var quote: Character?
            var escaped = false
            while i < s.endIndex {
                let c = s[i]
                if let q = quote {
                    if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == q { quote = nil }
                } else if quotes.contains(c) {
                    quote = c
                } else if s[i...].hasPrefix(closer) {
                    return i..<s.index(i, offsetBy: closer.count)
                }
                i = s.index(after: i)
            }
            return nil
        }
    }

    static func plainCloser(_ closer: String) -> (String) -> Range<String.Index>? { { $0.range(of: closer) } }
}

/// Llama 3.x writes a call as the whole reply: `{"name": "...", "parameters": {...}}`. Only a reply that starts with `{"name"`
/// is a call; text that merely starts with `{` is released as text as soon as it is clear it is not one.
struct LlamaJSONStreamParser: ToolCallStreamParser {
    private enum State { case start, collecting, text }
    private var state = State.start
    private var buf = ""
    private var afterCall = false
    private let tools: [ToolSpec]
    private(set) var dropped = 0

    init(tools: [ToolSpec]) { self.tools = tools }

    mutating func feed(_ chunk: String) -> [ToolParseEvent] {
        buf += chunk
        return drain()
    }

    mutating func finish() -> [ToolParseEvent] {
        var out = drain()
        switch state {
        case .collecting:
            logger.warning("[tool] unfinished call dropped (\(buf.count) chars)"); dropped += 1
        case .start:
            if !buf.isEmpty { out += [.text(buf)] }
        case .text: break
        }
        buf = ""
        return out
    }

    private mutating func plain(_ s: String) -> [ToolParseEvent] {
        var s = s
        if afterCall { s = String(s.drop { $0.isWhitespace }); if s.isEmpty { return [] }; afterCall = false }
        return s.isEmpty ? [] : [.text(s)]
    }

    private mutating func drain() -> [ToolParseEvent] {
        var out: [ToolParseEvent] = []
        if state == .start {
            let t = buf.drop { $0.isWhitespace }
            if t.isEmpty { return [] }
            guard t.first == "{" else { state = .text; let s = buf; buf = ""; return plain(s) }
            let r = t.dropFirst().drop { $0.isWhitespace }
            let target = "\"name\""
            if r.hasPrefix(target) { state = .collecting }
            else if target.hasPrefix(r) { return [] }
            else { state = .text; let s = buf; buf = ""; return plain(s) }
        }
        if state == .collecting {
            guard let end = Self.endOfObject(buf) else { return [] }
            let start = buf.firstIndex(of: "{")!
            let json = String(buf[start..<end])
            let rest = String(buf[end...])
            buf = ""
            state = .text
            if let c = Self.parseCall(json, tools: tools) { out.append(.call(c)); afterCall = true }
            else { logger.warning("[tool] malformed call dropped: \(json.prefix(80).debugDescription)"); dropped += 1 }
            out += plain(rest)
            return out
        }
        let s = buf; buf = ""
        return plain(s)
    }

    /// Index just past the `}` that closes the object starting at the first `{`.
    static func endOfObject(_ s: String) -> String.Index? {
        var depth = 0, inString = false, escaped = false
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else if c == "\"" { inString = true }
            else if c == "{" { depth += 1 }
            else if c == "}" { depth -= 1; if depth == 0 { return s.index(after: i) } }
            i = s.index(after: i)
        }
        return nil
    }

    /// `{"name": n, "parameters"|"arguments": {...}}` -> call.
    static func parseCall(_ json: String, tools: [ToolSpec], id: String? = nil) -> ToolCall? {
        guard case .object(let o)? = ToolJSON.parse(json),
              case .string(let name)? = o.first(where: { $0.key == "name" })?.value else { return nil }
        var args: [ToolArg] = []
        if let p = o.first(where: { $0.key == "parameters" || $0.key == "arguments" })?.value {
            switch p {
            case .object(let a): args = a
            case .string(let s): if case .object(let a)? = ToolJSON.parse(s) { args = a } else { return nil }
            case .null: break
            default: return nil
            }
        }
        return ToolCall.make(name: name, args: args, tools: tools, id: id)
    }
}
