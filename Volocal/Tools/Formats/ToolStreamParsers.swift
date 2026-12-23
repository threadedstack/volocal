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
        case (_?, nil): open = true
        case (nil, _?): open = false
        case (let o?, let c?): open = o > c
        }
        tail = String(s.suffix(8))
    }
    mutating func close() { open = false; tail = "" }
}

/// What the opener search found in the text so far.
enum OpenerMatch {
    /// A call starts here (the matched text is the opener).
    case found(Range<String.Index>)
    /// Not text and not a call (a Llama `<|python_tag|>`): dropped.
    case skip(Range<String.Index>)
    /// The last `n` characters may still become an opener: held back.
    case hold(Int)
    case none
}

/// Splits one streamed reply into text and calls for families whose calls sit between an opener and a closer
/// (Qwen `<tool_call>`, Hermes `<tool_call>`, LFM2 `<|tool_call_start|>`, Gemma 3 ```` ```tool_code ````, Llama JSON).
/// Anything that may still become an opener is held back; a call is reported only when complete; an unfinished call is
/// dropped (logged), never emitted as text. Whitespace before a call is trimmed, and so is whitespace right after it.
///
/// The events are for display and flow only. The verbatim text the model generated for each call is `callSpans`
/// (history for a local step is built from that text, never from the events).
struct BlockStreamParser: ToolCallStreamParser {
    /// Longest call body searched with quote awareness; beyond it a stray quote can no longer hide the closer.
    static let softLimit = 16_384
    /// Longest call block held; beyond it the block is dropped and the reply resumes as text.
    static let hardLimit = 65_536

    let matchOpener: (String) -> OpenerMatch
    /// Finds the end of a call in the text after the opener (the closer's range), nil while it has not arrived.
    let findCloser: (String) -> Range<String.Index>?
    /// Plain search for the same closer, used when `findCloser` found nothing in an over-long block.
    let fallbackCloser: (String) -> Range<String.Index>?
    /// The text between opener and closer -> the calls in it; nil = malformed (dropped).
    let parseBlock: (String) -> [ToolCall]?
    private var buf = ""
    private var inBlock = false
    private var opener = ""
    private var afterCall = false
    private var pendingWS = ""
    private var gap = ""
    private var rawCall = ""
    private var reasoning: ReasoningTracker
    private(set) var dropped = 0
    /// The verbatim generated text of every call block (opener, body, closer), in order.
    private(set) var callSpans: [String] = []
    /// Everything the model generated from the end of its spoken text to the end of its last call, byte for byte: the whitespace
    /// before the first call, the call blocks and the whitespace between them. History for a local step is
    /// `content + rawCallText` (the events trim that whitespace for display, so they must never be used to rebuild history).
    var rawCallText: String { rawCall }

    init(thinking: ThinkingMode, matchOpener: @escaping (String) -> OpenerMatch, findCloser: @escaping (String) -> Range<String.Index>?,
         fallbackCloser: @escaping (String) -> Range<String.Index>? = { _ in nil }, parseBlock: @escaping (String) -> [ToolCall]?) {
        self.matchOpener = matchOpener; self.findCloser = findCloser; self.fallbackCloser = fallbackCloser; self.parseBlock = parseBlock
        reasoning = ReasoningTracker(thinking: thinking)
    }

    /// Fixed opener and closer text; `quotes` are the string delimiters of the call syntax (a closer inside a string does not end the call).
    init(opener: String, closer: String, quotes: Set<Character> = [], thinking: ThinkingMode, parseBlock: @escaping (String) -> [ToolCall]?) {
        self.init(thinking: thinking, matchOpener: Self.literal(opener),
                  findCloser: quotes.isEmpty ? Self.plainCloser(closer) : Self.quoteAwareCloser(closer, quotes: quotes),
                  fallbackCloser: Self.plainCloser(closer), parseBlock: parseBlock)
    }

    /// The reply is currently inside reasoning (a call written inside it ends it).
    var inReasoning: Bool { reasoning.open }

    mutating func feed(_ chunk: String) -> [ToolParseEvent] {
        buf += chunk
        return drain()
    }

    mutating func finish() -> [ToolParseEvent] {
        var out = drain()
        if inBlock {
            logger.warning("[tool] unfinished call dropped (\(buf.count) chars)")
            dropped += 1; buf = ""; inBlock = false
        } else {
            out += text(buf, flush: true); buf = ""
        }
        return out
    }

    private mutating func text(_ chunk: String, flush: Bool = false) -> [ToolParseEvent] {
        var s = pendingWS + chunk
        pendingWS = ""
        if afterCall {
            let rest = String(s.drop { $0.isWhitespace })
            gap += String(s.dropLast(rest.count))
            if rest.isEmpty { return [] }
            s = rest
            gap = ""
            afterCall = false
        }
        if !flush {
            let trimmed = String(s.reversed().drop { $0.isWhitespace }.reversed())
            pendingWS = String(s.dropFirst(trimmed.count))
            s = trimmed
        }
        if s.isEmpty { return [] }
        reasoning.note(s)
        return [.text(s)]
    }

    private mutating func drain() -> [ToolParseEvent] {
        var out: [ToolParseEvent] = []
        while !buf.isEmpty {
            if !inBlock {
                switch matchOpener(buf) {
                case .found(let r):
                    out += text(String(buf[..<r.lowerBound]))
                    rawCall += afterCall ? gap : (rawCall.isEmpty ? pendingWS : "")
                    gap = ""
                    pendingWS = ""
                    opener = String(buf[r])
                    buf = String(buf[r.upperBound...])
                    inBlock = true
                    reasoning.close()
                    continue
                case .skip(let r):
                    out += text(String(buf[..<r.lowerBound]))
                    buf = String(buf[r.upperBound...])
                    continue
                case .hold(let n):
                    let cut = buf.index(buf.endIndex, offsetBy: -min(n, buf.count))
                    out += text(String(buf[..<cut]))
                    buf = String(buf[cut...])
                case .none:
                    out += text(buf); buf = ""
                }
                break
            }
            var r = findCloser(buf)
            if r == nil, buf.count > Self.softLimit { r = fallbackCloser(buf) }
            guard let r else {
                if buf.count > Self.hardLimit {
                    logger.warning("[tool] call block over \(Self.hardLimit) chars dropped")
                    dropped += 1; buf = ""; inBlock = false; afterCall = true
                }
                break
            }
            let inner = String(buf[..<r.lowerBound])
            callSpans.append(opener + String(buf[..<r.upperBound]))
            rawCall += callSpans[callSpans.count - 1]
            buf = String(buf[r.upperBound...])
            inBlock = false
            if let calls = parseBlock(inner), !calls.isEmpty {
                out += calls.map { .call($0) }
            } else {
                logger.warning("[tool] malformed call dropped: \(inner.prefix(80).debugDescription)")
                dropped += 1
            }
            afterCall = true
        }
        return out
    }

    // MARK: Openers

    /// A fixed opener string.
    static func literal(_ opener: String) -> (String) -> OpenerMatch {
        { s in
            if let r = s.range(of: opener) { return .found(r) }
            let n = heldPrefix(s, of: opener)
            return n > 0 ? .hold(n) : .none
        }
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

    /// Llama 3: a call is `{"name": "<registered tool>", ...}` anywhere in the reply (optionally after `<|python_tag|>`, which is
    /// not text). Any other `{` is ordinary text.
    static func llamaOpener(tools: [ToolSpec]) -> (String) -> OpenerMatch {
        let tag = "<|python_tag|>"
        return { s in
            var i = s.startIndex
            while i < s.endIndex {
                let rest = s[i...]
                if rest.hasPrefix(tag) { return .skip(i..<s.index(i, offsetBy: tag.count)) }
                if rest.first == "<", tag.hasPrefix(rest) { return .hold(rest.count) }
                if rest.first == "{" {
                    switch llamaCallStart(rest.dropFirst(), tools: tools) {
                    case .yes: return .found(i..<s.index(after: i))
                    case .maybe: return .hold(rest.count)
                    case .no: break
                    }
                }
                i = s.index(after: i)
            }
            return .none
        }
    }

    private enum Verdict { case yes, maybe, no }

    /// After a `{`: `"name"` `:` `"<known tool>"`.
    private static func llamaCallStart(_ after: Substring, tools: [ToolSpec]) -> Verdict {
        var r = after.drop { $0.isWhitespace }
        let key = "\"name\""
        if r.count < key.count { return key.hasPrefix(r) ? .maybe : .no }
        guard r.hasPrefix(key) else { return .no }
        r = r.dropFirst(key.count).drop { $0.isWhitespace }
        guard let colon = r.first else { return .maybe }
        guard colon == ":" else { return .no }
        r = r.dropFirst().drop { $0.isWhitespace }
        guard let quote = r.first else { return .maybe }
        guard quote == "\"" else { return .no }
        let name = r.dropFirst()
        if let end = name.firstIndex(of: "\"") { return tools.contains { $0.name == name[..<end] } ? .yes : .no }
        return tools.contains { $0.name.hasPrefix(name) } ? .maybe : .no
    }

    /// The `}` closing the object whose `{` was the opener (string-aware).
    static func objectCloser(_ s: String, stringAware: Bool = true) -> Range<String.Index>? {
        var depth = 1, inString = false, escaped = false
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if inString {
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
            } else if c == "\"" && stringAware { inString = true }
            else if c == "{" { depth += 1 }
            else if c == "}" { depth -= 1; if depth == 0 { return i..<s.index(after: i) } }
            i = s.index(after: i)
        }
        return nil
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

enum LlamaCalls {
    /// `{"name": n, "parameters"|"arguments": {...}}` -> call. A registered tool with unusable arguments gives an
    /// invalid-arguments call; text that is not a call of a registered tool gives nil.
    static func parse(_ json: String, tools: [ToolSpec], id: String? = nil) -> ToolCall? {
        guard case .object(let o)? = ToolJSON.parse(json) else {
            return ToolFormats.salvageName(json, tools: tools).map { ToolFormats.invalid(name: $0, reason: "the arguments are not valid JSON", raw: json, id: id) }
        }
        guard case .string(let name)? = o.first(where: { $0.key == "name" })?.value else { return nil }
        var args: [ToolArg] = []
        if let p = o.first(where: { $0.key == "parameters" || $0.key == "arguments" })?.value {
            switch p {
            case .object(let a): args = a
            case .string(let s):
                guard case .object(let a)? = ToolJSON.parse(s) else { return tools.contains { $0.name == name } ? ToolFormats.invalid(name: name, reason: "the arguments are not a JSON object", raw: s, id: id) : nil }
                args = a
            case .null: break
            default: return tools.contains { $0.name == name } ? ToolFormats.invalid(name: name, reason: "the arguments are not a JSON object", raw: ToolJSON.dumps(p), id: id) : nil
            }
        }
        return ToolCall.make(name: name, args: args, tools: tools, id: id, raw: json)
    }
}
