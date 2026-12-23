import CryptoKit
import Foundation
import Jinja
import LlamaSwift

private let logger = VLog.logger("gguf")

/// A chat template taken from a GGUF's `tokenizer.chat_template` (A04b).
struct GGUFSource: Codable, Equatable, Sendable {
    enum Engine: String, Codable, Sendable {
        /// `llama_chat_apply_template`: ONLY for a template that exactly matches a known one (R2).
        case llama
        /// swift-jinja: any other template.
        case jinja
    }
    var engine: Engine
    var text: String
    var bosToken: String
    var eosToken: String
    /// Boolean template kwarg that switches reasoning (`enable_thinking`), nil when the template has none.
    var thinkKwarg: String?
}

/// How a GGUF template behaves with thinking off/on, derived by rendering it (R2: the Qwen3.5 behaviour is
/// NOT assumed to equal Qwen3).
struct ThinkDerivation: Codable, Equatable, Sendable {
    var kwarg: String?
    /// What the template appends after the assistant header with thinking off / on.
    var offTail: String
    var onTail: String
    /// The last characters of the full rendered generation prompt in each mode.
    var offEnd: String = ""
    var onEnd: String = ""
}

/// Outcome of picking a template for a model (`[gguf]` log, `state.llm`, evidence).
struct TemplateSelection: Equatable, Sendable {
    var template: ChatTemplate
    /// `llama_chat_apply` | `jinja` | `preset-sniff` | `chatml`
    var source: String
    var verdict: TemplateVerdict
    var think: ThinkDerivation?
    /// Candidates tried (and rejected) before this one.
    var rejected: [String]
    /// True when no candidate passed the control-token check (UI shows a 'template mismatch' badge).
    var mismatch: Bool { !verdict.ok }
}

enum GGUFTemplateRenderer {
    // MARK: Rendering

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var parsed: [String: Template] = [:]

    private static func compiled(_ text: String) throws -> Template {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let t = parsed[text] { return t }
        // llama.cpp renders chat templates with trim_blocks and lstrip_blocks on.
        let t = try Template(text, with: .init(lstripBlocks: true, trimBlocks: true))
        parsed[text] = t
        return t
    }

    /// With `tooling` (spec 4I) a template that renders tools gets them through Jinja (the engine is forced: `llama_chat_apply_template`
    /// knows no tools); any other template gets the tool section and calls/results as plain messages.
    static func render(_ src: GGUFSource, _ messages: [ChatMessage], addGenerationPrompt: Bool,
                       thinking: ThinkingMode, tooling: ToolPrompt? = nil, toolRole: String? = nil) throws -> String {
        if let t = tooling {
            if t.format.templateRendersTools {
                return try renderJinja(src, messages, addGenerationPrompt: addGenerationPrompt, thinking: thinking, tooling: t)
            }
            return try render(src, t.markupMessages(messages), addGenerationPrompt: addGenerationPrompt, thinking: thinking, toolRole: t.toolRoleName)
        }
        switch src.engine {
        case .llama: return try applyLlama(src.text, messages, addAssistant: addGenerationPrompt, toolRole: toolRole)
        case .jinja: return try renderJinja(src, messages, addGenerationPrompt: addGenerationPrompt, thinking: thinking, toolRole: toolRole)
        }
    }

    static func renderJinja(_ src: GGUFSource, _ messages: [ChatMessage], addGenerationPrompt: Bool,
                            thinking: ThinkingMode, tooling: ToolPrompt? = nil, toolRole: String? = nil) throws -> String {
        let template = try compiled(src.text)
        let msgs: [Value] = tooling.map { $0.jinjaMessages(messages) }
            ?? messages.map { .object(["role": .string($0.role == .tool ? toolRole ?? "tool" : $0.role.rawValue), "content": .string($0.content)]) }
        var ctx: [String: Value] = [
            "messages": .array(msgs),
            "add_generation_prompt": .boolean(addGenerationPrompt),
            "bos_token": .string(src.bosToken),
            "eos_token": .string(src.eosToken),
        ]
        if let t = tooling {
            if !t.tools.isEmpty { ctx["tools"] = t.jinjaTools }
            for (k, v) in t.jinjaKwargs { ctx[k] = v }
        }
        if let k = src.thinkKwarg { ctx[k] = .boolean(thinking == .on) }
        return try template.render(ctx)
    }

    static func applyLlama(_ template: String, _ messages: [ChatMessage], addAssistant: Bool, toolRole: String? = nil) throws -> String {
        let roles = messages.map { strdup($0.role == .tool ? toolRole ?? "tool" : $0.role.rawValue) }
        let contents = messages.map { strdup($0.content) }
        defer { roles.forEach { free($0) }; contents.forEach { free($0) } }
        var chat: [llama_chat_message] = []
        for i in messages.indices { chat.append(llama_chat_message(role: UnsafePointer(roles[i]), content: UnsafePointer(contents[i]))) }
        var cap = max(1024, messages.reduce(0) { $0 + $1.content.utf8.count } * 2 + template.utf8.count)
        for _ in 0..<2 {
            var buf = [CChar](repeating: 0, count: cap)
            let n = llama_chat_apply_template(template, chat, chat.count, addAssistant, &buf, Int32(cap))
            if n < 0 { throw GGUFError.llamaRejected }
            if Int(n) <= cap { return String(decoding: buf[0..<Int(n)].map { UInt8(bitPattern: $0) }, as: UTF8.self) }
            cap = Int(n)
        }
        throw GGUFError.llamaRejected
    }

    // MARK: Render failures and normalisation

    private static let failLock = NSLock()
    nonisolated(unsafe) private static var _failures = 0
    nonisolated(unsafe) private static var _lastFailure = ""
    static var renderFailures: Int { failLock.lock(); defer { failLock.unlock() }; return _failures }
    static var lastRenderFailure: String { failLock.lock(); defer { failLock.unlock() }; return _lastFailure }
    static func noteRenderFailure(_ e: Error) {
        failLock.lock(); _failures += 1; _lastFailure = e.localizedDescription; failLock.unlock()
    }

    /// Merges consecutive same-role messages (templates with strict alternation reject them). Tool results and assistant steps
    /// with calls are never merged: each result answers its own call.
    static func normalise(_ msgs: [ChatMessage]) -> [ChatMessage] {
        var out: [ChatMessage] = []
        for m in msgs {
            if let l = out.last, l.role == m.role, m.role != .tool, l.toolCalls.isEmpty, m.toolCalls.isEmpty,
               l.toolCallText == nil, m.toolCallText == nil {
                out[out.count - 1] = ChatMessage(role: l.role, content: l.content + "\n\n" + m.content, images: l.images + m.images)
            }
            else { out.append(m) }
        }
        return out
    }

    /// Folds system turns into the first user turn (templates that reject a system role).
    static func foldSystem(_ msgs: [ChatMessage]) -> [ChatMessage] {
        let sys = msgs.filter { $0.role == .system }.map(\.content).joined(separator: "\n\n")
        var rest = msgs.filter { $0.role != .system }
        guard !sys.isEmpty else { return rest }
        if let i = rest.firstIndex(where: { $0.role == .user }) { rest[i] = ChatMessage(role: .user, content: sys + "\n\n" + rest[i].content) }
        else { rest.insert(ChatMessage(role: .user, content: sys), at: 0) }
        return rest
    }

    // MARK: Known templates

    /// Stable FNV-1a hash of the whitespace-trimmed template text.
    static func fingerprint(_ text: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in text.trimmingCharacters(in: .whitespacesAndNewlines).utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }

    /// Templates that are an EXACT match for a pattern `llama_chat_apply_template` implements (hash -> label).
    /// Anything else goes through swift-jinja: llama's matcher is substring-based and accepts close-but-wrong
    /// formats (R2). Entries are captured from the dev GGUFs on device and cross-checked against Jinja in
    /// `GGUFMetadataModelTests`.
    static let knownExact: [String: String] = [
        "d19b6ff3a49deea5": "gemma-3-1b-it",
    ]

    /// Preset id sniffed from the template text (fallback when Jinja cannot render it).
    static func sniffPreset(_ text: String) -> ChatTemplate {
        if text.contains("<|im_start|>") { return text.contains("<think>") || text.contains("enable_thinking") ? ChatTemplates.qwen3 : ChatTemplates.chatml }
        if text.contains("<start_of_turn>") { return ChatTemplates.gemma }
        if text.contains("<|start_header_id|>") { return text.contains("Cutting Knowledge Date") ? ChatTemplates.llama32 : ChatTemplates.llama3 }
        if text.contains("[INST]") { return ChatTemplates.mistral }
        if text.contains("<|user|>") && text.contains("<|end|>") { return ChatTemplates.phi3 }
        return ChatTemplates.chatml
    }

    // MARK: Building a ChatTemplate

    static func makeTemplate(meta: GGUFMetadata, engine: GGUFSource.Engine) -> ChatTemplate? {
        guard let text = meta.chatTemplate, !text.isEmpty else { return nil }
        let kwarg = text.contains("enable_thinking") ? "enable_thinking" : nil
        let src = GGUFSource(engine: engine, text: text, bosToken: meta.bosToken ?? "", eosToken: meta.eosToken ?? "", thinkKwarg: kwarg)
        return ChatTemplate(
            id: "gguf", displayName: "GGUF (\(meta.name ?? meta.arch))", style: .gguf, bos: meta.bosToken ?? "",
            eos: meta.eosToken ?? "", stopWords: meta.eosToken.map { [$0] } ?? [], defaultSystemPrompt: "",
            thinkingPolicy: kwarg.map { .templateKwarg($0) } ?? .none, gguf: src)
    }

    static func deriveThink(_ src: GGUFSource) -> ThinkDerivation {
        guard let k = src.thinkKwarg else { return ThinkDerivation(kwarg: nil, offTail: "", onTail: "") }
        let msgs = [ChatMessage(role: .user, content: "hi")]
        let off = (try? render(src, msgs, addGenerationPrompt: true, thinking: .off)) ?? ""
        let on = (try? render(src, msgs, addGenerationPrompt: true, thinking: .on)) ?? ""
        let common = zip(off, on).prefix { $0 == $1 }.count
        return ThinkDerivation(kwarg: k, offTail: String(off.dropFirst(common)), onTail: String(on.dropFirst(common)),
                               offEnd: String(off.suffix(40)), onEnd: String(on.suffix(40)))
    }

    // MARK: Control-token check (R3-22)

    private static let pipeMarker = try! NSRegularExpression(pattern: "<\\|[^|<>\\s]{1,48}\\|>")
    private static let literalMarkers = ["<start_of_turn>", "<end_of_turn>", "<bos>", "<eos>", "<s>", "</s>"]

    /// Plain-text delimiters (G1 #11): bracketed/angled words that are single special tokens in some vocabularies
    /// (Mistral v3+) but ordinary multi-token text in others (Mistral v1/Llama 2), so they cannot be required to be
    /// one token unconditionally. See `verify` for the rule.
    static let textDelimiters = ["[INST]", "[/INST]", "[SYSTEM_PROMPT]", "[/SYSTEM_PROMPT]", "[AVAILABLE_TOOLS]",
                                 "[/AVAILABLE_TOOLS]", "[TOOL_CALLS]", "[TOOL_RESULTS]", "[/TOOL_RESULTS]", "<<SYS>>", "<</SYS>>"]

    /// Control markers the rendered text uses (stable order).
    static func markers(in rendered: String) -> [String] {
        var out: [String] = []
        let ns = rendered as NSString
        for m in pipeMarker.matches(in: rendered, range: NSRange(location: 0, length: ns.length)) {
            let s = ns.substring(with: m.range)
            if !out.contains(s) { out.append(s) }
        }
        for l in literalMarkers + textDelimiters where rendered.contains(l) && !out.contains(l) { out.append(l) }
        return out
    }

    static let sampleConversation: [ChatMessage] = [
        .init(role: .system, content: "S"), .init(role: .user, content: "U1"),
        .init(role: .assistant, content: "A1"), .init(role: .user, content: "U2"),
    ]

    /// Tokenizes every control marker the template renders with `parse_special=true`; each must be exactly one
    /// token for the model's vocabulary (a Gemma GGUF forced to ChatML fails: `<|im_start|>` becomes several).
    ///
    /// Plain-text delimiters (`[INST]`, `<<SYS>>` ...) follow a different rule, because older vocabularies
    /// legitimately split them into several tokens: a multi-token delimiter is accepted only when the model's OWN
    /// GGUF template (`modelTemplate`) uses that same delimiter (the model was trained on that text). When the
    /// model's template does not contain it (a Gemma/Llama/Qwen GGUF forced onto the Mistral preset), the
    /// delimiter must be exactly one token like every other control marker, else it is a mismatch.
    static func verify(_ template: ChatTemplate, source: String, modelTemplate: String? = nil,
                       tokenCount: (String) async -> Int) async -> TemplateVerdict {
        let rendered = template.render(sampleConversation, addGenerationPrompt: true, thinking: .off)
        var counts: [String: Int] = [:]
        var bad: [String] = []
        var asText: [String] = []
        for m in markers(in: rendered) {
            let n = await tokenCount(m)
            counts[m] = n
            if n == 1 { continue }
            if textDelimiters.contains(m), n > 1, let own = modelTemplate, own.contains(m) { asText.append(m); continue }
            bad.append(m)
        }
        if rendered.isEmpty { bad.append("<empty render>") }
        return TemplateVerdict(templateID: template.id, source: source, ok: bad.isEmpty, markers: counts, mismatched: bad,
                               textDelimiters: asText.isEmpty ? nil : asText)
    }

    // MARK: Selection

    /// Chooses a working template for a GGUF without the user picking one (A04b acceptance). Candidates in
    /// order: llama_chat_apply (exact known template only) or swift-jinja, then the sniffed preset, then
    /// ChatML. Each must render a sample conversation and pass the control-token check; if none does, the
    /// first candidate is returned with `mismatch == true`.
    static func select(meta: GGUFMetadata, tokenCount: (String) async -> Int) async -> TemplateSelection {
        var candidates: [(ChatTemplate, String)] = []
        if let text = meta.chatTemplate, !text.isEmpty {
            let exact = knownExact[fingerprint(text)] != nil
            if exact, let t = makeTemplate(meta: meta, engine: .llama),
               (try? applyLlama(text, sampleConversation, addAssistant: true)) != nil {
                candidates.append((t, "llama_chat_apply"))
            }
            if let t = makeTemplate(meta: meta, engine: .jinja), (try? renderJinja(t.gguf!, sampleConversation, addGenerationPrompt: true, thinking: .off)) != nil {
                candidates.append((t, "jinja"))
            }
            let sniffed = sniffPreset(text)
            candidates.append((sniffed, "preset-sniff"))
        }
        if !candidates.contains(where: { $0.0.id == ChatTemplates.chatml.id }) { candidates.append((ChatTemplates.chatml, "chatml")) }

        var rejected: [String] = []
        var first: (ChatTemplate, String, TemplateVerdict)?
        for (t, source) in candidates {
            let v = await verify(t, source: source, modelTemplate: meta.chatTemplate, tokenCount: tokenCount)
            if first == nil { first = (t, source, v) }
            if v.ok {
                let think = t.gguf.map { deriveThink($0) }
                logger.info("[gguf] template selected id=\(t.id) source=\(source) rejected=[\(rejected.joined(separator: ","))] markers=\(v.markers.count)")
                if let th = think, th.kwarg != nil { logger.info("[gguf] think derived kwarg=\(th.kwarg ?? "") off_tail=\(th.offTail.debugDescription) on_tail=\(th.onTail.debugDescription)") }
                return TemplateSelection(template: t, source: source, verdict: v, think: think, rejected: rejected)
            }
            rejected.append("\(source):\(v.mismatched.joined(separator: "|"))")
        }
        let f = first!
        logger.warning("[gguf] template mismatch id=\(f.0.id) source=\(f.1) rejected=[\(rejected.joined(separator: ","))]")
        return TemplateSelection(template: f.0, source: f.1, verdict: f.2, think: f.0.gguf.map { deriveThink($0) }, rejected: rejected)
    }
}
