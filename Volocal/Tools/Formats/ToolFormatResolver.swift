import Foundation

private let logger = VLog.logger("tool")

/// Chooses the native tool format of a loaded model (spec 4I): a per-model override, else the GGUF template's own markers,
/// else the architecture, else the compact fallback. The choice is logged (`[tool] format=<id>`).
enum ToolFormatResolver {
    static let ids = ["qwen35", "hermes", "llama3", "lfm2", "gemma3", "compact"]

    /// Architectures trained on the Hermes `<tool_call>` JSON convention (Qwen2.x and Qwen3 chat models; a Hermes-style template
    /// is also recognised by its own markers). A ChatML template of any other family has no native format: it gets `compact`.
    static let hermesArchitectures = ["qwen2", "qwen3", "hermes"]

    struct Choice: Equatable {
        var id: String
        /// `override` | `template` | `arch` | `fallback`
        var source: String
        /// An override id that is not a known format (ignored; logged).
        var ignoredOverride: String? = nil
    }

    // MARK: Template constructs

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// The template reads a `tools` variable (`{% if tools %}`, `tools is defined`, `{% for tool in tools %}`, `{{ tools }}`).
    static func rendersTools(_ t: String) -> Bool {
        matches(#"\{%-?\s*(if|elif|for|set)\b[^%]*\btools\b"#, in: t) || matches(#"\btools\s+is\s+(not\s+)?(defined|none)\b"#, in: t)
            || matches(#"\{\{-?[^}]*\btools\b"#, in: t)
    }

    /// The template renders assistant `tool_calls` (`{% for tool_call in message.tool_calls %}`, `'tool_calls' in message`, ...).
    static func rendersCalls(_ t: String) -> Bool {
        matches(#"\{%-?\s*(if|elif|for|set)\b[^%]*\btool_calls\b"#, in: t) || matches(#"\{\{-?[^}]*\btool_calls\b"#, in: t)
            || matches(#"['"]tool_calls['"]\s+(is\s+defined|in\b)"#, in: t)
    }

    /// The format for `id`; `templateText` tells whether the model's own template renders `tools` / `tool_calls`.
    static func format(id: String, templateText: String?, conversationStart: Date = Date()) -> (any ToolFormat)? {
        let t = templateText ?? ""
        let tools = rendersTools(t), calls = rendersCalls(t)
        switch id {
        case "qwen35": return Qwen35ToolFormat(templateRendersTools: tools, templateRendersCalls: calls)
        case "hermes": return HermesToolFormat(templateRendersTools: tools, templateRendersCalls: calls)
        case "llama3": return Llama3ToolFormat(templateRendersTools: tools, templateRendersCalls: calls, date: Llama3ToolFormat.dateString(conversationStart))
        case "lfm2": return LFM2ToolFormat(templateRendersTools: tools, templateRendersCalls: calls)
        case "gemma3": return Gemma3ToolFormat()
        case "compact": return CompactToolFormat()
        default: return nil
        }
    }

    /// Which family a template / architecture belongs to.
    static func choose(templateText: String?, arch: String?, override: String? = nil) -> Choice {
        var ignored: String?
        if let o = override, !o.isEmpty {
            if ids.contains(o) { return Choice(id: o, source: "override") }
            ignored = o
        }
        func pick(_ id: String, _ source: String) -> Choice { Choice(id: id, source: source, ignoredOverride: ignored) }
        let t = templateText ?? ""
        let a = (arch ?? "").lowercased()
        if t.contains("<function=") && t.contains("<parameter=") { return pick("qwen35", "template") }
        if t.contains("<|tool_call_start|>") || t.contains("List of tools:") { return pick("lfm2", "template") }
        if t.contains("<|start_header_id|>") && (t.contains("ipython") || t.contains("Cutting Knowledge Date")) { return pick("llama3", "template") }
        if t.contains("<tool_call>") && t.contains("\"arguments\"") { return pick("hermes", "template") }
        if a.hasPrefix("qwen35") { return pick("qwen35", "arch") }
        if a.hasPrefix("lfm2") { return pick("lfm2", "arch") }
        if a.hasPrefix("gemma") { return pick("gemma3", "arch") }
        if a == "llama" && t.contains("<|start_header_id|>") { return pick("llama3", "arch") }
        if hermesArchitectures.contains(where: { a.hasPrefix($0) }) { return pick("hermes", "arch") }
        if t.contains("<start_of_turn>") { return pick("gemma3", "template") }
        return pick("compact", "fallback")
    }

    /// Resolves and logs the format for a model. `conversationStart` is the date of the conversation's first turn (Llama 3 writes
    /// it in the system prompt, so it must not change while the conversation goes on).
    static func resolve(templateText: String?, arch: String?, override: String? = nil, conversationStart: Date = Date()) -> any ToolFormat {
        let c = choose(templateText: templateText, arch: arch, override: override)
        if let bad = c.ignoredOverride { logger.warning("[tool] unknown format override \"\(bad)\" ignored (known: \(ids.joined(separator: ", ")))") }
        logger.info("[tool] format=\(c.id) source=\(c.source) arch=\(arch ?? "")")
        return format(id: c.id, templateText: templateText, conversationStart: conversationStart) ?? CompactToolFormat()
    }
}
