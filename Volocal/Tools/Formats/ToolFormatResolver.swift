import Foundation

private let logger = VLog.logger("tool")

/// Chooses the native tool format of a loaded model (spec 4I): a per-model override, else the GGUF template's own markers,
/// else the architecture, else the compact fallback. The choice is logged (`[tool] format=<id>`).
enum ToolFormatResolver {
    static let ids = ["qwen35", "hermes", "llama3", "lfm2", "gemma3", "compact"]

    struct Choice: Equatable {
        var id: String
        /// `override` | `template` | `arch` | `fallback`
        var source: String
    }

    /// The format for `id`; `templateText` tells whether the model's own template renders `tools` / `tool_calls`.
    static func format(id: String, templateText: String?) -> (any ToolFormat)? {
        let t = templateText ?? ""
        let tools = t.contains("tools"), calls = t.contains("tool_calls")
        switch id {
        case "qwen35": return Qwen35ToolFormat(templateRendersTools: tools, templateRendersCalls: calls)
        case "hermes": return HermesToolFormat(templateRendersTools: tools, templateRendersCalls: calls)
        case "llama3": return Llama3ToolFormat(templateRendersTools: tools, templateRendersCalls: calls)
        case "lfm2": return LFM2ToolFormat(templateRendersTools: tools)
        case "gemma3": return Gemma3ToolFormat()
        case "compact": return CompactToolFormat()
        default: return nil
        }
    }

    /// Which family a template / architecture belongs to.
    static func choose(templateText: String?, arch: String?, override: String? = nil) -> Choice {
        if let o = override, ids.contains(o) { return Choice(id: o, source: "override") }
        let t = templateText ?? ""
        let a = (arch ?? "").lowercased()
        if t.contains("<function=") && t.contains("<parameter=") { return Choice(id: "qwen35", source: "template") }
        if a.hasPrefix("lfm2") || t.contains("<|tool_call_start|>") || t.contains("List of tools:") { return Choice(id: "lfm2", source: a.hasPrefix("lfm2") ? "arch" : "template") }
        if t.contains("<|start_header_id|>") && (t.contains("ipython") || t.contains("Cutting Knowledge Date")) { return Choice(id: "llama3", source: "template") }
        if t.contains("<tool_call>") && t.contains("\"arguments\"") { return Choice(id: "hermes", source: "template") }
        if a.hasPrefix("gemma") || t.contains("<start_of_turn>") { return Choice(id: "gemma3", source: a.hasPrefix("gemma") ? "arch" : "template") }
        if a == "llama" && t.contains("<|start_header_id|>") { return Choice(id: "llama3", source: "arch") }
        if a.hasPrefix("qwen3") && t.contains("<|im_start|>") { return Choice(id: "hermes", source: "arch") }
        if t.contains("<|im_start|>") { return Choice(id: "hermes", source: "template") }
        return Choice(id: "compact", source: "fallback")
    }

    /// Resolves and logs the format for a model.
    static func resolve(templateText: String?, arch: String?, override: String? = nil) -> any ToolFormat {
        let c = choose(templateText: templateText, arch: arch, override: override)
        logger.info("[tool] format=\(c.id) source=\(c.source) arch=\(arch ?? "")")
        return format(id: c.id, templateText: templateText) ?? CompactToolFormat()
    }
}
