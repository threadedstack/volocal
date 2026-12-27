import Foundation

private let logger = VLog.logger("tmpl")

struct ChatMessage: Equatable, Codable, Sendable {
    enum Role: String, Codable, Sendable { case system, user, assistant, tool }
    var role: Role
    var content: String
    /// Images attached to this message, in order (spec 4H); rendered as one media marker each before `content`.
    var images: [VisionImage] = []
    /// Assistant step: the tool calls it made (spec 4I), rendered by the active `ToolFormat`.
    var toolCalls: [ToolCall] = []
    /// `tool` message: the call this result answers.
    var toolCallID: String? = nil
    /// Assistant tool step: the call markup the local model generated, verbatim. Renderers use it as the assistant content
    /// when present, else render `toolCalls` through the format; never both. `content` then holds only spoken text.
    var toolCallText: String? = nil
    /// How many of the LAST `images` are continuous camera frames (V05); they sit last, after any image the user attached.
    var frameCount = 0
    /// Cached tokens of `content` as counted by `tokenizer`, for the budget: a cache, never part of the message's identity, not
    /// encoded. Whoever changes `content` clears it.
    var tokens: Int? = nil
    var tokenizer: String? = nil
    /// The history message this was made from (not encoded, not part of equality): lets the provider hand a new count back.
    var sourceID: UUID? = nil
    /// The row of the message's first utterance in the saved timeline (not encoded, not part of equality): the memory block shows only the
    /// notes of rows before the first message the prompt carries verbatim (4.2).
    var seq: Int64? = nil

    static func == (a: ChatMessage, b: ChatMessage) -> Bool {
        a.role == b.role && a.content == b.content && a.images == b.images && a.toolCalls == b.toolCalls && a.toolCallID == b.toolCallID
            && a.toolCallText == b.toolCallText && a.frameCount == b.frameCount
    }
}

extension ChatMessage {
    private enum CodingKeys: String, CodingKey { case role, content, images, toolCalls, toolCallID, toolCallText, frameCount }
    /// Lenient: messages encoded before images existed (fixtures, saved state) decode with no images.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(role: try c.decode(Role.self, forKey: .role), content: try c.decode(String.self, forKey: .content),
                  images: try c.decodeIfPresent([VisionImage].self, forKey: .images) ?? [],
                  toolCalls: try c.decodeIfPresent([ToolCall].self, forKey: .toolCalls) ?? [],
                  toolCallID: try c.decodeIfPresent(String.self, forKey: .toolCallID),
                  toolCallText: try c.decodeIfPresent(String.self, forKey: .toolCallText),
                  frameCount: try c.decodeIfPresent(Int.self, forKey: .frameCount) ?? 0)
    }
}

/// A chat template preset (A04). Hard-coded from PocketPal's template definitions
/// (`pocketpal-ai/src/utils/chat.ts`): the rendered string is what gets tokenized with `parse_special=true`.
/// GGUF/Jinja templates arrive in A04b (`id == "gguf"`); until then the fallback chain is
/// user-chosen preset -> ChatML.
struct ChatTemplate: Identifiable, Equatable, Codable, Sendable {
    enum Style: String, Codable, Sendable { case chatml, llama3, llama32, gemma, phi3, mistral, gguf }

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
    /// The GGUF-embedded template this entry renders (A04b); non-nil exactly when `style == .gguf`.
    var gguf: GGUFSource? = nil

    // MARK: Rendering

    /// Renders `messages`. With `continueFinalAssistant` and a trailing assistant message, that message is
    /// rendered as an OPEN assistant turn (no EOS) so generation continues from its text (mood-tag prefill
    /// M03, remote continuation R02); the Qwen empty-think block precedes the partial text when thinking is off.
    func render(_ messages: [ChatMessage], addGenerationPrompt: Bool = true,
                thinking: ThinkingMode = .off, continueFinalAssistant: Bool = false, tooling: ToolPrompt? = nil) -> String {
        var msgs = (tooling?.format.place(messages) ?? messages).map { ChatTemplates.renderable($0) }
        var prefill = ""
        var generationPrompt = addGenerationPrompt
        if style == .gguf, continueFinalAssistant, thinking == .off, let last = msgs.last, last.role == .assistant {
            // R3-21: generic sentinel cut; a template that swallows the sentinel disables the prefill.
            let head = Array(msgs.dropLast())
            if let r = ChatTemplates.renderContinuation(head, prefill: last.content, render: { m in
                renderBody(m, generationPrompt: false, thinking: thinking, tooling: tooling)
            }) { return r }
            logger.warning("[tmpl] prefill disabled reason=sentinel")
            return renderBody(head, generationPrompt: true, thinking: thinking, tooling: tooling)
        }
        if continueFinalAssistant, let last = msgs.last, last.role == .assistant {
            prefill = last.content
            msgs.removeLast()
            generationPrompt = true
        }
        return renderBody(msgs, generationPrompt: generationPrompt, thinking: thinking, tooling: tooling) + prefill
    }

    /// False when the rendered text already carries the BOS (gemma, llama3, mistral): adding it again would
    /// put two BOS tokens at the start of the prompt.
    func addSpecial(forRendered rendered: String) -> Bool {
        bos.isEmpty || !rendered.hasPrefix(bos)
    }

    /// Stop strings for this template (see `StopWords.collect` for the GGUF/EOS-augmented list).
    var stops: [String] { stopWords }

    private func renderBody(_ given: [ChatMessage], generationPrompt: Bool, thinking: ThinkingMode, tooling: ToolPrompt? = nil) -> String {
        let prefill = thinkingPolicy.generationPrefill(thinking)
        // A GGUF template renders tools itself (`GGUFTemplateRenderer`); presets get calls and results as plain messages.
        var msgs = given
        if style != .gguf, let t = tooling { msgs = t.markupMessages(given) }
        switch style {
        case .gguf:
            guard let g = gguf else { return ChatTemplates.chatml.render(msgs, addGenerationPrompt: generationPrompt, thinking: thinking, tooling: tooling) }
            // Real history can trip a template's own checks (raise_exception on consecutive same-role turns or a
            // misplaced system message): retry with normalised messages, then the model's own sniffed preset,
            // and only then ChatML. Every failure is counted (`state.llm.templateRenderFailures`).
            do {
                return try GGUFTemplateRenderer.render(g, msgs, addGenerationPrompt: generationPrompt, thinking: thinking, tooling: tooling)
            } catch {
                GGUFTemplateRenderer.noteRenderFailure(error)
                let norm = GGUFTemplateRenderer.normalise(msgs)
                if norm != msgs, let r = try? GGUFTemplateRenderer.render(g, norm, addGenerationPrompt: generationPrompt, thinking: thinking, tooling: tooling) { return r }
                let folded = GGUFTemplateRenderer.foldSystem(norm)
                if folded != norm, let r = try? GGUFTemplateRenderer.render(g, folded, addGenerationPrompt: generationPrompt, thinking: thinking, tooling: tooling) { return r }
                let preset = GGUFTemplateRenderer.sniffPreset(g.text)
                logger.error("[tmpl] gguf render failed: \(error.localizedDescription); falling back to preset \(preset.id)")
                return preset.render(msgs, addGenerationPrompt: generationPrompt, thinking: thinking, tooling: tooling)
            }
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
                s += "<|start_header_id|>\(m.role == .tool ? "ipython" : m.role.rawValue)<|end_header_id|>\n\n\(content)<|eot_id|>"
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
    func fitInput(persona: String, rules: [String] = [], memory: String = "", protectedSuffix: String, history: [ChatMessage],
                  thinking: ThinkingMode, imageTokens: (VisionImage) -> Int = { _ in 0 },
                  tooling: ToolPrompt? = nil) -> PromptFitter.Input {
        let probe = style == .gguf ? ggufFrames(thinking: thinking, tooling: tooling) : nil
        func turn(_ m: ChatMessage) -> PromptFitter.Turn {
            // Tool steps: the call text is the assistant row's body; a result row has its own framing.
            if let t = tooling, m.role == .assistant, !m.toolCalls.isEmpty || m.toolCallText != nil {
                let f = probe?.call ?? frame(for: .assistant)
                let calls = m.toolCallText ?? t.format.renderCalls(m.toolCalls.map(ChatTemplates.sanitized))
                return .init(head: f.head, body: ChatTemplates.sanitize(m.content) + calls, tail: f.tail, imageTokens: 0)
            }
            let f = (tooling != nil && m.role == .tool ? probe?.tool : nil) ?? probe?.frame(m.role) ?? frame(for: m.role)
            return .init(head: f.head, body: ChatTemplates.sanitize(m.content), tail: f.tail,
                         imageTokens: m.images.reduce(0) { $0 + imageTokens($1) } + (m.frameCount > 0 ? ChatTemplates.frameHintTokens : 0),
                         sizeExtra: m.toolCallText ?? m.toolCalls.map { c in c.name + " " + c.args.map { "\($0.key)=\($0.value.text)" }.joined(separator: " ") + (c.body ?? "") }.joined(separator: "\n"))
        }
        let sys = probe?.frame(.system) ?? frame(for: .system)
        let kept = history.filter { $0.role != .system }
        var turns = kept.map(turn)
        // A user turn, its tool steps and its reply form one group; an assistant entry with calls and its results one step.
        var group = 0, step = 0, inStep = false
        for (i, m) in kept.enumerated() {
            if m.role == .user { group += 1; inStep = false }
            if m.role == .assistant { inStep = !m.toolCalls.isEmpty; if inStep { step += 1 } }
            turns[i].group = group; turns[i].source = i
            if inStep { turns[i].step = step }
        }
        if turns.isEmpty { turns = [turn(ChatMessage(role: .user, content: ""))] }
        // The newest image set is protected like the newest turn: older turns go first, the images last.
        let protectedFrom = kept.lastIndex(where: { !$0.images.isEmpty })
        return .init(systemHead: sys.head, persona: ChatTemplates.sanitize(persona), ruleTexts: rules.map(ChatTemplates.sanitize), memory: ChatTemplates.sanitize(memory),
                     protectedSuffix: ChatTemplates.sanitize(protectedSuffix), systemTail: sys.tail, turns: turns, protectedFrom: protectedFrom,
                     generationPrefix: probe?.generationPrefix ?? (frame(for: .assistant).head + thinkingPolicy.generationPrefill(thinking)))
    }

    /// Per-role framing of a GGUF template, found by rendering sentinel-bearing messages and slicing the text
    /// between them. The text between two turns is attributed wholly to the earlier turn's tail (and the text
    /// after the last user turn is the generation prefix), so sizes are a few tokens conservative.
    private struct GGUFFrames {
        var system: (head: String, tail: String)
        var user: (head: String, tail: String)
        var assistant: (head: String, tail: String)
        var generationPrefix: String
        /// Framing of an assistant step with calls and of a tool result (only when the turn has tools).
        var call: (head: String, tail: String)?
        var tool: (head: String, tail: String)?
        func frame(_ r: ChatMessage.Role) -> (head: String, tail: String) {
            switch r { case .system: return system; case .user, .tool: return user; case .assistant: return assistant }   // tool rows: sized as user until the V04 formats render them
        }
    }

    private func ggufFrames(thinking: ThinkingMode, tooling: ToolPrompt? = nil) -> GGUFFrames {
        let m = ["VLCSYS", "VLCUS1", "VLCAS1", "VLCUS2"]
        let msgs = [ChatMessage(role: .system, content: m[0]), ChatMessage(role: .user, content: m[1]),
                    ChatMessage(role: .assistant, content: m[2]), ChatMessage(role: .user, content: m[3])]
        let r = renderBody(msgs, generationPrompt: true, thinking: thinking)
        var cursor = r.startIndex
        var parts: [String] = []   // text before m0, between m0-m1, m1-m2, m2-m3, after m3
        for mark in m {
            guard let hit = r.range(of: mark, range: cursor..<r.endIndex) else {
                // Template swallowed a message: size conservatively as ChatML.
                let f = frame(for: .user)
                return GGUFFrames(system: f, user: f, assistant: f, generationPrefix: "")
            }
            parts.append(String(r[cursor..<hit.lowerBound]))
            cursor = hit.upperBound
        }
        parts.append(String(r[cursor...]))
        var frames = GGUFFrames(system: (parts[0], parts[1]), user: ("", parts[2]), assistant: ("", parts[3]), generationPrefix: parts[4])
        if let t = tooling { toolFrames(into: &frames, thinking: thinking, tooling: t) }
        return frames
    }

    /// Framing of a tool step and a tool result, by rendering a conversation that has one and slicing between sentinels.
    /// Everything between two rows goes to the earlier row's tail except the call and result heads, so sizes stay a few
    /// tokens conservative.
    private func toolFrames(into frames: inout GGUFFrames, thinking: ThinkingMode, tooling: ToolPrompt) {
        let call = ToolCall(id: "vlc", name: "VLCCALL")
        let msgs = [ChatMessage(role: .system, content: "VLCSYS"), ChatMessage(role: .user, content: "VLCUS1"),
                    ChatMessage(role: .assistant, content: "", toolCalls: [call]),
                    ChatMessage(role: .tool, content: "VLCTOOL", toolCallID: "vlc"), ChatMessage(role: .user, content: "VLCUS2")]
        let r = renderBody(msgs, generationPrompt: true, thinking: thinking, tooling: ToolPrompt(format: tooling.format, tools: []))
        guard let a = r.range(of: "VLCUS1"), let b = r.range(of: "VLCCALL", range: a.upperBound..<r.endIndex),
              let c = r.range(of: "VLCTOOL", range: b.upperBound..<r.endIndex),
              let d = r.range(of: "VLCUS2", range: c.upperBound..<r.endIndex) else { return }
        let toCall = String(r[a.upperBound..<b.lowerBound])
        let userTail = frames.user.tail
        frames.call = (toCall.hasPrefix(userTail) ? String(toCall.dropFirst(userTail.count)) : toCall, "")
        frames.tool = (String(r[b.upperBound..<c.lowerBound]), String(r[c.upperBound..<d.lowerBound]))
    }

    private func frame(for role: ChatMessage.Role) -> (head: String, tail: String) {
        switch style {
        case .gguf: return ("", "")   // sized by `ggufFrames`
        case .chatml: return ("<|im_start|>\(role.rawValue)\n", "<|im_end|>\n")
        case .llama3, .llama32:
            let pre = role == .system ? bos + (style == .llama32 ? Self.llama32Preamble : "") : ""
            return (pre + "<|start_header_id|>\(role == .tool ? "ipython" : role.rawValue)<|end_header_id|>\n\n", "<|eot_id|>")
        case .gemma:
            let r = role == .assistant ? "model" : "user"
            return ((role == .system ? bos : "") + "<start_of_turn>\(r)\n", "<end_of_turn>\n")
        case .phi3: return ("<|\(role.rawValue)|>\n", "<|end|>\n")
        case .mistral:
            switch role {
            case .system: return (bos, "\n\n")
            case .user, .tool: return ("[INST] ", " [/INST]")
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
    /// Id of the GGUF-derived template (`ChatTemplate.gguf`); not in `all` (it only exists for a loaded model).
    static let ggufID = "gguf"

    // MARK: Injection safety

    private static let zwj = "\u{200D}"
    private static let literalMarkers = [
        "<start_of_turn>", "<end_of_turn>", "<bos>", "<eos>", "<s>", "</s>", "[INST]", "[/INST]", "<pad>", "<unk>",
        "<think>", "</think>", "<thinking>", "</thinking>", "<thought>", "</thought>", "<tool_call>", "</tool_call>",
        "<start_of_image>", "<end_of_image>",
    ]
    private static let pipeMarker = try! NSRegularExpression(pattern: "<\\|[^|<>\\n]{1,48}\\|>")

    /// A message as the template renders it: one media marker per image in front of the (neutralised) text, as
    /// llama.cpp's `common/chat.cpp` does. The images themselves travel separately, in the same order.
    static func renderable(_ m: ChatMessage) -> ChatMessage {
        let frames = min(m.frameCount, m.images.count)
        return ChatMessage(role: m.role, content: MediaMarker.prefix(forImages: m.images.count - frames) + frameHint(m.frameCount)
                           + MediaMarker.prefix(forImages: frames) + sanitize(m.content),
                           toolCalls: m.toolCalls.map(sanitized), toolCallID: m.toolCallID, toolCallText: m.toolCallText,
                           frameCount: m.frameCount)
    }

    /// The words that introduce a turn's camera frames; the user message is this text, the frames oldest first, then the user's words.
    static let frameHintText = "(these are your own camera frames, oldest first, newest last; answer from what you see in them) "
    static func frameHint(_ n: Int) -> String { n > 0 ? frameHintText : "" }
    /// Tokens the hint takes (an upper bound), counted by the prompt fitter.
    static let frameHintTokens = 32

    /// A call whose argument text can never become a control token when the history is rendered again.
    static func sanitized(_ c: ToolCall) -> ToolCall {
        func clean(_ v: ToolValue) -> ToolValue {
            switch v {
            case .string(let s): return .string(sanitize(s))
            case .array(let a): return .array(a.map(clean))
            case .object(let o): return .object(o.map { ToolArg(key: $0.key, value: clean($0.value)) })
            default: return v
            }
        }
        var c = c
        c.args = c.args.map { ToolArg(key: $0.key, value: clean($0.value)) }
        c.body = c.body.map(sanitize)
        return c
    }

    /// Neutralises control-token strings (`<|im_end|>`, `<start_of_turn>`, `<|eot_id|>`, `[INST]` ...) in
    /// untrusted text by inserting a zero-width joiner after the first character, so tokenizing with
    /// `parse_special=true` can never turn user/assistant/persona text into a real control token. Idempotent.
    static func sanitize(_ text: String) -> String {
        guard text.contains("<") || text.contains("[") else { return text }
        var out = text
        // The media marker (the launch's random one, mtmd's default and any `<__media_..__>`): a transcript must
        // never be able to place an image in the prompt.
        if out.contains("<__media") {
            let mns = out as NSString
            for m in MediaMarker.pattern.matches(in: out, range: NSRange(location: 0, length: mns.length)).reversed() {
                let r = Range(m.range, in: out)!
                out.replaceSubrange(r, with: String(out[r].prefix(1)) + zwj + String(out[r].dropFirst()))
            }
        }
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
        let ggufTemplate = ggufTemplate ?? template.gguf?.text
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
