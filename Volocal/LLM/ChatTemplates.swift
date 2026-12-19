import Foundation

struct ChatMessage: Equatable, Codable, Sendable {
    enum Role: String, Codable, Sendable { case system, user, assistant }
    var role: Role
    var content: String
}

/// A chat template preset (A04). Hard-coded from PocketPal's template definitions
/// (`pocketpal-ai/src/utils/chat.ts`): the rendered string is what gets tokenized with `parse_special=true`.
/// GGUF/Jinja templates arrive in A04b (`id == "gguf"`); until then the fallback chain is
/// user-chosen preset -> ChatML.
struct ChatTemplate: Identifiable, Equatable, Codable, Sendable {
    enum Style: String, Codable, Sendable { case chatml, llama3, llama32, gemma, phi3, mistral }

    let id: String
    let displayName: String
    let style: Style
    /// Text the template starts a conversation with (empty if it has none). When the rendered prompt starts
    /// with it the tokenizer must NOT add a BOS of its own (see `addSpecial(forRendered:)`).
    var bos: String
    var eos: String
    var stopWords: [String]
    var defaultSystemPrompt: String
    var thinkingPolicy: ThinkingPolicy

    // MARK: Rendering

    /// Renders `messages`. With `continueFinalAssistant` and a trailing assistant message, that message is
    /// rendered as an OPEN assistant turn (no EOS) so generation continues from its text (mood-tag prefill
    /// M03, remote continuation R02); the Qwen empty-think block precedes the partial text when thinking is off.
    func render(_ messages: [ChatMessage], addGenerationPrompt: Bool = true,
                thinking: ThinkingMode = .off, continueFinalAssistant: Bool = false) -> String {
        var msgs = messages.map { ChatMessage(role: $0.role, content: ChatTemplates.sanitize($0.content)) }
        var prefill = ""
        var generationPrompt = addGenerationPrompt
        if continueFinalAssistant, let last = msgs.last, last.role == .assistant {
            prefill = last.content
            msgs.removeLast()
            generationPrompt = true
        }
        return renderBody(msgs, generationPrompt: generationPrompt, thinking: thinking) + prefill
    }

    /// False when the rendered text already carries the BOS (gemma, llama3, mistral): adding it again would
    /// put two BOS tokens at the start of the prompt.
    func addSpecial(forRendered rendered: String) -> Bool {
        bos.isEmpty || !rendered.hasPrefix(bos)
    }

    /// Stop strings for this template (see `StopWords.collect` for the GGUF/EOS-augmented list).
    var stops: [String] { stopWords }

    private func renderBody(_ msgs: [ChatMessage], generationPrompt: Bool, thinking: ThinkingMode) -> String {
        let prefill = thinkingPolicy.generationPrefill(thinking)
        switch style {
        case .chatml:
            var s = ""
            for m in msgs { s += "<|im_start|>\(m.role.rawValue)\n\(m.content)<|im_end|>\n" }
            if generationPrompt { s += "<|im_start|>assistant\n" + prefill }
            return s
        case .llama3, .llama32:
            var s = bos
            var all = msgs
            if style == .llama32, !all.contains(where: { $0.role == .system }) {
                all.insert(ChatMessage(role: .system, content: ""), at: 0)
            }
            var sawSystem = false
            for m in all {
                var content = m.content
                if m.role == .system, !sawSystem, style == .llama32 { content = Self.llama32Preamble + content }
                if m.role == .system { sawSystem = true }
                s += "<|start_header_id|>\(m.role.rawValue)<|end_header_id|>\n\n\(content)<|eot_id|>"
            }
            if generationPrompt { s += "<|start_header_id|>assistant<|end_header_id|>\n\n" + prefill }
            return s
        case .gemma:
            var s = bos
            for m in Self.foldSystem(msgs) {
                s += "<start_of_turn>\(m.role == .assistant ? "model" : "user")\n\(m.content)<end_of_turn>\n"
            }
            if generationPrompt { s += "<start_of_turn>model\n" + prefill }
            return s
        case .phi3:
            var s = ""
            for m in msgs { s += "<|\(m.role.rawValue)|>\n\(m.content)<|end|>\n" }
            if generationPrompt { s += "<|assistant|>\n" + prefill }
            return s
        case .mistral:
            var s = bos
            for m in Self.foldSystem(msgs) {
                s += m.role == .assistant ? "\(m.content)</s>" : "[INST] \(m.content) [/INST]"
            }
            if generationPrompt { s += prefill }
            return s
        }
    }

    /// Templates without a system role: the system text becomes the head of the first user turn (or its own
    /// user turn when the conversation starts with the assistant).
    static func foldSystem(_ msgs: [ChatMessage]) -> [ChatMessage] {
        let system = msgs.filter { $0.role == .system }.map(\.content).filter { !$0.isEmpty }.joined(separator: "\n\n")
        var rest = msgs.filter { $0.role != .system }
        guard !system.isEmpty else { return rest }
        if let first = rest.first, first.role == .user {
            rest[0].content = system + "\n\n" + first.content
        } else {
            rest.insert(ChatMessage(role: .user, content: system), at: 0)
        }
        return rest
    }

    static let llama32Preamble = "Cutting Knowledge Date: December 2023\nToday Date: 26 Jul 2024\n\n"

    // MARK: Prompt fitting frame

    /// Per-role wrapping used to size the prompt (A01 `PromptFitter`). Templates that fold the system text
    /// into the first user turn are sized as if the system block were its own turn (a few tokens
    /// conservative); the final string always comes from `render`.
    func fitInput(persona: String, protectedSuffix: String, history: [ChatMessage],
                  thinking: ThinkingMode) -> PromptFitter.Input {
        func turn(_ m: ChatMessage) -> PromptFitter.Turn {
            let f = frame(for: m.role)
            return .init(head: f.head, body: ChatTemplates.sanitize(m.content), tail: f.tail)
        }
        let sys = frame(for: .system)
        var turns = history.filter { $0.role != .system }.map(turn)
        if turns.isEmpty { turns = [turn(ChatMessage(role: .user, content: ""))] }
        return .init(systemHead: sys.head, persona: ChatTemplates.sanitize(persona),
                     protectedSuffix: ChatTemplates.sanitize(protectedSuffix), systemTail: sys.tail, turns: turns,
                     generationPrefix: frame(for: .assistant).head + thinkingPolicy.generationPrefill(thinking))
    }

    private func frame(for role: ChatMessage.Role) -> (head: String, tail: String) {
        switch style {
        case .chatml: return ("<|im_start|>\(role.rawValue)\n", "<|im_end|>\n")
        case .llama3, .llama32:
            let pre = role == .system ? bos + (style == .llama32 ? Self.llama32Preamble : "") : ""
            return (pre + "<|start_header_id|>\(role.rawValue)<|end_header_id|>\n\n", "<|eot_id|>")
        case .gemma:
            let r = role == .assistant ? "model" : "user"
            return ((role == .system ? bos : "") + "<start_of_turn>\(r)\n", "<end_of_turn>\n")
        case .phi3: return ("<|\(role.rawValue)|>\n", "<|end|>\n")
        case .mistral:
            switch role {
            case .system: return (bos, "\n\n")
            case .user: return ("[INST] ", " [/INST]")
            case .assistant: return ("", "</s>")
            }
        }
    }
}

enum ChatTemplates {
    static let defaultID = "qwen3"
    static let fallbackID = "chatml"

    static let chatml = ChatTemplate(
        id: "chatml", displayName: "ChatML", style: .chatml, bos: "", eos: "<|im_end|>",
        stopWords: ["<|im_end|>"], defaultSystemPrompt: "You are a helpful assistant.", thinkingPolicy: .none)
    static let qwen3 = ChatTemplate(
        id: "qwen3", displayName: "Qwen3 / Qwen3.5 (ChatML + think)", style: .chatml, bos: "", eos: "<|im_end|>",
        stopWords: ["<|im_end|>", "<|endoftext|>"], defaultSystemPrompt: "You are a helpful assistant.",
        thinkingPolicy: .prefillEmptyBlock)
    static let llama3 = ChatTemplate(
        id: "llama3", displayName: "Llama 3", style: .llama3, bos: "<|begin_of_text|>", eos: "<|eot_id|>",
        stopWords: ["<|eot_id|>", "<|end_of_text|>"],
        defaultSystemPrompt: "You are a helpful conversational chat assistant. You are precise, concise, and casual.",
        thinkingPolicy: .none)
    static let llama32 = ChatTemplate(
        id: "llama32", displayName: "Llama 3.2", style: .llama32, bos: "<|begin_of_text|>", eos: "<|eot_id|>",
        stopWords: ["<|eot_id|>", "<|end_of_text|>"], defaultSystemPrompt: "", thinkingPolicy: .none)
    static let gemma = ChatTemplate(
        id: "gemma", displayName: "Gemma", style: .gemma, bos: "<bos>", eos: "<end_of_turn>",
        stopWords: ["<end_of_turn>"],
        defaultSystemPrompt: "You are a helpful conversational chat assistant. You are precise, concise, and casual.",
        thinkingPolicy: .none)
    static let phi3 = ChatTemplate(
        id: "phi3", displayName: "Phi-3", style: .phi3, bos: "", eos: "<|end|>",
        stopWords: ["<|end|>", "<|endoftext|>"],
        defaultSystemPrompt: "You are a helpful conversational chat assistant. You are precise, concise, and casual.",
        thinkingPolicy: .none)
    static let mistral = ChatTemplate(
        id: "mistral", displayName: "Mistral", style: .mistral, bos: "<s>", eos: "</s>",
        stopWords: ["</s>"], defaultSystemPrompt: "You are a helpful assistant.", thinkingPolicy: .none)
    static let smollm = ChatTemplate(
        id: "smollm", displayName: "SmolLM", style: .chatml, bos: "", eos: "<|im_end|>",
        stopWords: ["<|im_end|>"], defaultSystemPrompt: "You are a helpful assistant.", thinkingPolicy: .none)

    static let all: [ChatTemplate] = [qwen3, chatml, llama3, llama32, gemma, phi3, mistral, smollm]

    static func preset(_ id: String?) -> ChatTemplate? {
        guard let id else { return nil }
        return all.first { $0.id == id }
    }

    /// Fallback chain: user-chosen preset -> (GGUF template, A04b) -> ChatML.
    static func resolve(_ id: String?) -> ChatTemplate { preset(id) ?? chatml }

    // MARK: Injection safety

    private static let zwj = "\u{200D}"
    private static let literalMarkers = [
        "<start_of_turn>", "<end_of_turn>", "<bos>", "<eos>", "<s>", "</s>", "[INST]", "[/INST]", "<pad>", "<unk>",
        "<think>", "</think>", "<thinking>", "</thinking>", "<thought>", "</thought>", "<tool_call>", "</tool_call>",
        "<start_of_image>", "<end_of_image>",
    ]
    private static let pipeMarker = try! NSRegularExpression(pattern: "<\\|[^|<>\\n]{1,48}\\|>")

    /// Neutralises control-token strings (`<|im_end|>`, `<start_of_turn>`, `<|eot_id|>`, `[INST]` ...) in
    /// untrusted text by inserting a zero-width joiner after the first character, so tokenizing with
    /// `parse_special=true` can never turn user/assistant/persona text into a real control token. Idempotent.
    static func sanitize(_ text: String) -> String {
        guard text.contains("<") || text.contains("[") else { return text }
        var out = text
        let ns = out as NSString
        let matches = pipeMarker.matches(in: out, range: NSRange(location: 0, length: ns.length))
        for m in matches.reversed() {
            let r = Range(m.range, in: out)!
            out.replaceSubrange(r, with: String(out[r].prefix(1)) + zwj + String(out[r].dropFirst()))
        }
        for marker in literalMarkers where out.contains(marker) {
            out = out.replacingOccurrences(of: marker, with: String(marker.prefix(1)) + zwj + String(marker.dropFirst()))
        }
        return out
    }

    // MARK: Generic prefill (GGUF/Jinja templates, R3-21)

    /// Render with the final assistant content = a unique sentinel and cut the rendered prompt at the
    /// sentinel's start, so any trailing EOS/newline or think handling of the template is removed; then
    /// append `prefill`. Returns nil (prefill disabled) when the template swallowed the sentinel.
    static func renderContinuation(_ messages: [ChatMessage], prefill: String,
                                   render: ([ChatMessage]) -> String) -> String? {
        let sentinel = "VOLOCAL_SENTINEL_\(UUID().uuidString)"
        let rendered = render(messages + [ChatMessage(role: .assistant, content: sentinel)])
        guard let r = rendered.range(of: sentinel) else { return nil }
        return String(rendered[..<r.lowerBound]) + prefill
    }
}

/// Stop strings (PocketPal `stops` list) plus the template's own and the model's EOS text.
enum StopWords {
    static let known = [
        "</s>", "<|eot_id|>", "<|end_of_text|>", "<|im_end|>", "<|EOT|>", "<|END_OF_TURN_TOKEN|>",
        "<|end_of_turn|>", "<end_of_turn>", "<|endoftext|>", "<|return|>", "<|END_RESPONSE|>",
    ]

    /// Template stops + EOS text + every known stop string the GGUF template mentions (deduplicated, in order).
    static func collect(template: ChatTemplate, ggufTemplate: String? = nil, eosToken: String? = nil) -> [String] {
        var out: [String] = []
        func add(_ s: String?) { if let s, !s.isEmpty, !out.contains(s) { out.append(s) } }
        template.stopWords.forEach { add($0) }
        add(eosToken)
        if let g = ggufTemplate { known.filter { g.contains($0) }.forEach { add($0) } }
        return out
    }
}

/// Streaming stop-string matcher. Holds back any output suffix that is still a prefix of a stop string, so a
/// split `<|im_` never reaches TTS; on a full match everything before the match is released and the stop
/// text is dropped. (`llama_vocab_is_eog` remains an always-on stop in `LlamaContext`.)
/// Decoder text -> stop matcher -> think filter. Extracted from `LLMManager.generate` so the ordering and
/// flush behaviour are testable. A stop string always ends the stream, even inside a think block (stop
/// strings are control tokens that are never legitimate reasoning text).
struct OutputPipeline {
    private var matcher: StopWordMatcher
    private(set) var think: ThinkFilter
    init(stops: [String], startInsideThink: Bool = false) {
        matcher = StopWordMatcher(stops)
        think = ThinkFilter(startInside: startInsideThink)
    }
    var stopped: Bool { matcher.stopped }
    var matched: String? { matcher.matched }
    /// Returns the text safe to emit now.
    mutating func feed(_ raw: String, flush: Bool = false) -> String {
        var text = matcher.feed(raw)
        if flush { text += matcher.flush() }
        var out = think.feed(text)
        if flush { out += think.finish() }
        return out
    }
}

struct StopWordMatcher {
    private let stops: [[UInt8]]
    private var held: [UInt8] = []
    private(set) var stopped = false
    /// The stop string that ended the stream.
    private(set) var matched: String?

    init(_ stops: [String]) {
        self.stops = stops.filter { !$0.isEmpty }.map { Array($0.utf8) }
    }

    /// Returns the text safe to emit. After `stopped` becomes true further input is ignored.
    mutating func feed(_ text: String) -> String {
        guard !stopped else { return "" }
        held += Array(text.utf8)
        // Full match: earliest occurrence of any stop string.
        var hit: (idx: Int, len: Int)?
        for s in stops {
            if let i = Self.find(s, in: held), hit == nil || i < hit!.idx { hit = (i, s.count) }
        }
        if let h = hit {
            let out = String(decoding: held[..<h.idx], as: UTF8.self)
            matched = String(decoding: held[h.idx..<(h.idx + h.len)], as: UTF8.self)
            held = []
            stopped = true
            return out
        }
        // Hold the longest suffix that is a proper prefix of some stop string.
        var keep = 0
        for s in stops {
            for n in stride(from: min(held.count, s.count - 1), to: keep, by: -1) where held.suffix(n).elementsEqual(s.prefix(n)) {
                keep = n
                break
            }
        }
        let cut = held.count - keep
        let out = String(decoding: held[..<cut], as: UTF8.self)
        held = Array(held[cut...])
        return out
    }

    /// End of stream without a stop: the held partial text was not a stop string after all.
    mutating func flush() -> String {
        guard !stopped else { return "" }
        defer { held = [] }
        return String(decoding: held, as: UTF8.self)
    }

    private static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard needle.count <= hay.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] && hay[i..<(i + needle.count)].elementsEqual(needle) {
            return i
        }
        return nil
    }
}
