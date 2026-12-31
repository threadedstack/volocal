import Foundation

private let logger = VLog.logger("tool")

/// The local model's own tool calling (spec 4I): everything one pass of a tool-enabled turn needs besides the model itself.
///
/// - The first position of the reply is decided by the model's own probability of the format's call opener (`isCall`: p(opener) at
///   the last prompt token >= `calibratedThreshold`) -> it writes the call (the opener token is forced); anything else -> the `[mood:`
///   stub prefilled with the prompt stays. The compact format decides by its two-step top choice (`startsCall`).
/// - Once an opener is generated the rest of the call is generated under the format's lazy grammar (`grammarSpec`).
/// - The streamed text goes through the format's parser (`NativeToolPass`): text is passed on, calls are collected, and the
///   exact generated call text is kept for the history.
enum NativeToolCalling {
    // MARK: First position

    /// True when `piece` (the text of the model's top first token) starts the format's call opener: the whole opener (a single
    /// token such as `<tool_call>` or `<|tool_call_start|>`) or its first token (`{`, `{"`, a fence of backticks).
    static func startsCall(_ piece: String, opener: String) -> Bool {
        let p = piece.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !opener.isEmpty else { return false }
        return opener.hasPrefix(p) || p.hasPrefix(opener)
    }

    /// What two openers (a call and the mood tag) share at their start, when the first token cannot tell them apart (the compact
    /// format's `[call:` and `[mood:` both begin with `[`): that text is written first, then the next choice decides.
    static func sharedHead(_ opener: String, _ stub: String) -> String {
        String(zip(opener, stub).prefix { $0 == $1 }.map(\.0))
    }

    /// The first-position decision is the model's own probability of the call opener (softmax of the logits read at the last prompt
    /// token), not whether it is the single most likely token: the call is made when p(opener) reaches this. Measured on the iPhone with
    /// Volocal v5 loaded, memory erased and a fresh chat (`tool_decide`, table in `docs/ai/evidence/T04/call-calibration.json`, written by `scripts/call-calibrate.py`): with
    /// `look` and `search_memory` on offer all 42 memory questions of `memory-phrases.json` (lowest 0.9997) and all 42 look phrases of `tool-phrases.json` (lowest 0.9859) are at
    /// or above it; none of the 48 unrelated phrases of the memory file is and 1 of the 48 of the look file is ("can you see why that is funny?", 0.9923). The value is the rule's
    /// on the core and calibration phrases of both sets together: the largest gap between the share of calling phrases that call and the share of unrelated phrases that call,
    /// ties to the higher value. The default for every offer without its own value below (`look` alone, `look` with the memory tool, tools of tests).
    /// `MemoryCallThresholdTests` asserts these counts and recomputes the value from the table.
    static let calibratedThreshold = 0.98
    #if DEBUG
    nonisolated(unsafe) static var openerThreshold = calibratedThreshold   // `tool_decide {threshold}` calibrates with it
    #else
    static let openerThreshold = calibratedThreshold
    #endif

    /// The call threshold when the memory tool is the only tool on offer (`look` absent, no `knowledge_search`). Measured on the iPhone
    /// with `search_memory` alone over `memory-phrases.json`: all 42 memory questions are at or above it (lowest 0.9997) and none of the 48
    /// unrelated phrases or the 4 camera questions is (the camera questions reach 0.907). The rule's value on the core and calibration phrases of that set, as for
    /// `calibratedThreshold`; `MemoryCallThresholdTests` asserts the counts and recomputes both values.
    static let memoryOnlyThreshold = 0.99

    /// The call threshold of the offer `search_memory` + `knowledge_search` (`look` absent). Measured on the iPhone with Volocal v5
    /// loaded over `knowledge-phrases.json` (`tool_decide`, the `knowledge` part of `docs/ai/evidence/T04/call-calibration.json`): 49 of the 51 `knowledge` and
    /// `memory` phrases are at or above it (below it: "Tell me something interesting about octopuses." 0.831 and "Tell me a fun fact about space." 0.639) and none of the
    /// 39 unrelated phrases (sums, chat, feelings, opinions); on core and calibration, the phrases the value is chosen on, 30 of 31 calling phrases and 0 of 23 unrelated are.
    /// The value is the rule's: the largest gap between the share of calling phrases that call and the share of unrelated phrases that call, ties to the higher value.
    /// `KnowledgeCallThresholdTests` recomputes it from the table.
    static let knowledgeOfferThreshold = 0.94

    /// The call threshold of the offer `look`, `search_memory`, `knowledge_search` in this order (the app's offer with the camera on). The rule's value on the union of
    /// the three phrase files at this offer (`knowledge.threeToolTable` and the `three-tools` set): should-call rows are the look, memory and knowledge phrases, unrelated rows
    /// the `none` phrases; on core and calibration 77 of 79 calling phrases and 12 of 83 unrelated phrases are at or above it (the unrelated phrases of
    /// `memory-phrases.json` include fact questions, which this offer rightly sends to `knowledge_search`). `KnowledgeCallThresholdTests` recomputes it.
    static let threeToolOfferThreshold = 0.96

    /// The same for the order the Debug build lists the tools in (`search_memory`, `knowledge_search`, `look`): 78 of 79 calling phrases and 13 of 83 unrelated phrases on
    /// core and calibration at this value.
    static let debugOrderOfferThreshold = 0.93

    /// The call threshold of the offer `search_memory`, `knowledge_search`, `calculate` (`look` absent: the app's normal state). Measured on the iPhone with Volocal v5 loaded
    /// over `knowledge-phrases.json` (its four sums expect `calculate`), `calculate-phrases.json` (the 20 sums) and "Translate hello into Spanish." (`tool_decide`,
    /// `VolocalTests/Resources/calculate-call-calibration.json`, written by `scripts/calc-calibrate.py`): 74 of the 75 phrases that should call (`knowledge`, `memory`, `calculate`)
    /// are at or above it (below it: "Tell me a fun fact about space." 0.602) and none of the 35 unrelated phrases; on core and calibration 45 of 45 and 0 of 21.
    /// "Translate hello into Spanish." measured 0.151. The value is the rule's. `CalculateCallThresholdTests` recomputes it.
    static let calculateOfferThreshold = 0.77

    /// The same offer with `look` last (the order the Debug builds list it in) and first (the Release build's order): on the phrases that belong to the three always-on tools the share
    /// that call at `openerThreshold` is lower than the three-tool offer's at its value (65 and 64 of 75 against 74 of 75), so each order has the rule's value on its own table
    /// (look, memory, knowledge and calculate phrases as should-call, the `none` phrases as unrelated): 69 of 69 calling phrases and 0 of 21 unrelated on core and calibration at each.
    static let calculateLookLastThreshold = 0.87
    static let calculateLookFirstThreshold = 0.88

    /// The threshold for the tools on offer, by the exact list: each of the offers above has its own measured value; any other offer (`look` alone or with the memory
    /// tool, or tools of tests) keeps `openerThreshold`.
    static func threshold(for tools: [ToolSpec]) -> Double {
        switch tools.map(\.name) {
        case ["search_memory"]: return memoryOnlyThreshold
        case ["search_memory", "knowledge_search"]: return knowledgeOfferThreshold
        case ["look", "search_memory", "knowledge_search"]: return threeToolOfferThreshold
        case ["search_memory", "knowledge_search", "look"]: return debugOrderOfferThreshold
        case ["search_memory", "knowledge_search", "calculate"]: return calculateOfferThreshold
        case ["search_memory", "knowledge_search", "calculate", "look"]: return calculateLookLastThreshold
        case ["look", "search_memory", "knowledge_search", "calculate"]: return calculateLookFirstThreshold
        default: return openerThreshold
        }
    }

    /// Whether the first position is a call. A format whose opener shares its first characters with the mood stub (compact `[call:` /
    /// `[mood:`) has no single opener token whose probability means "call": it decides only by the two-step top choice (`startsCall`).
    static func isCall(p: Double?, piece: String, opener: String, stub: String, threshold: Double? = nil) -> Bool {
        if !sharedHead(opener, stub).isEmpty { return startsCall(piece, opener: opener) }
        if let p { return p >= (threshold ?? openerThreshold) }
        return startsCall(piece, opener: opener)
    }

    // MARK: Grammar

    /// The text whose appearance starts the lazy grammar. Llama 3 writes a call as a bare JSON object, so the trigger is the part
    /// that makes it one (`{"name":`), not the `{` any text may contain.
    static func trigger(_ format: any ToolFormat) -> String {
        format.id == "llama3" ? "{\"name\":" : format.callOpener
    }

    /// Tag-like markers of the format's call syntax (`<tool_call>`, `</tool_call>`, `<|tool_call_start|>`, `<|tool_call_end|>`): the ones
    /// that are control tokens show as text only when asked for (a marker that is an ordinary token renders the same either way).
    static func specialTexts(_ format: any ToolFormat) -> [String] {
        let sample = format.renderCalls([ToolCall(id: "x", name: "x", args: [ToolArg(key: "a", value: .string("b"))])])
        var out: [String] = []
        let tag = try! NSRegularExpression(pattern: #"</?[A-Za-z_|]+>"#)
        for text in [format.callOpener, sample] {
            for m in tag.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let r = Range(m.range, in: text), !out.contains(String(text[r])) { out.append(String(text[r])) }
            }
        }
        return out
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: LlamaContext.ToolGrammarSpec] = [:]

    /// The grammar of this format for these tools, built once per set and kept (the build is plain string work, done off the main
    /// thread by the caller). Nil for a format without a grammar.
    nonisolated static func grammarSpec(format: any ToolFormat, tools: [ToolSpec]) -> LlamaContext.ToolGrammarSpec? {
        guard !tools.isEmpty, format.maxParallelCalls > 0 else { return nil }
        let key = format.id + "|" + tools.map { t in
            "\(t.name)\u{1}\((try? JSONEncoder().encode(t.schema)).map { String(decoding: $0, as: UTF8.self) } ?? "")"
        }.joined(separator: "\u{2}")
        cacheLock.lock()
        if let hit = cache[key] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let g = format.grammar(tools)
        guard !g.isEmpty else { return nil }
        let spec = LlamaContext.ToolGrammarSpec(grammar: g, literal: trigger(format), specialTexts: specialTexts(format))
        cacheLock.lock(); cache[key] = spec; cacheLock.unlock()
        return spec
    }
}

/// One pass of a tool-enabled reply: the format's parser over the streamed text.
struct NativeToolPass {
    let format: any ToolFormat
    private var parser: any ToolCallStreamParser
    /// The calls of the pass, in the order the model wrote them.
    private(set) var calls: [ToolCall] = []
    /// Text generated after the last call was dropped (the reply continues after the results).
    private(set) var droppedAfterCall = 0

    init(format: any ToolFormat, tools: [ToolSpec], thinking: ThinkingMode) {
        self.format = format
        parser = format.makeParser(tools: tools, thinking: thinking)
    }

    /// Streamed text in -> the text to pass on (spoken, parsed for moods). A call is held until complete; text that follows a call
    /// in the same pass is not passed on (the pass ends in tool calls; the reply goes on after the results).
    mutating func feed(_ chunk: String) -> String { take(parser.feed(chunk)) }

    /// End of the pass: releases held text (an unfinished call is dropped, never spoken).
    mutating func finish() -> String { take(parser.finish()) }

    private mutating func take(_ events: [ToolParseEvent]) -> String {
        var out = ""
        for e in events {
            switch e {
            case .text(let t):
                if calls.isEmpty { out += t } else { droppedAfterCall += t.count }
            case .call(let c): calls.append(c)
            }
        }
        return out
    }

    /// Everything generated from the end of the spoken text to the end of the last call, byte for byte (nil when the pass made no
    /// call): the history entry of the step is its spoken text plus this.
    var rawCallText: String? {
        guard !calls.isEmpty, let text = (parser as? BlockStreamParser)?.rawCallText, !text.isEmpty else { return nil }
        return text
    }
}
