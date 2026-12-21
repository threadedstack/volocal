#if DEBUG
import Foundation

private let logger = VLog.logger("harness")

/// X05 harness command: `kv_quality`, the KV-cache quantisation quality check of the per-architecture matrix.
@MainActor
enum HarnessCommandsMatrix {
    /// Greedy decode of the same template-rendered prompt on a f16-KV context and on a q8_0-KV context (flash attention on).
    /// Reports both replies and how far they agree, so a model whose output degrades under KV quantisation is visible.
    static func install(pipeline: VoicePipeline) {
        // kv_quality{model?, maxTokens?: 40, text?}
        Harness.shared.register("kv_quality") { args in
            let path = try HarnessCommandsGGUF.resolve(args["model"] as? String)
            let maxTokens = (args["maxTokens"] as? Int) ?? 40
            let text = (args["text"] as? String) ?? "Hi! Name three colors, then say hello to me in one sentence."
            let meta = try GGUFInfoStore.shared.metadata(path: path)
            return try await HarnessCommandsSampling.withActiveModelParked(pipeline: pipeline) {
                var runs: [[String: Any]] = []
                var replies: [String] = []
                for (k, v, fa) in [(KVCacheType.f16, KVCacheType.f16, FlashAttnMode.auto), (.q8_0, .q8_0, .enabled)] {
                    var o = LlamaLoadOptions()
                    o.params = try ContextInitParams().applying(["nCtx": 2048, "cacheTypeK": k.rawValue, "cacheTypeV": v.rawValue, "flashAttn": fa.rawValue])
                    let ctx = try LlamaContext.create(path: path, options: o)
                    let sel = await GGUFTemplateRenderer.select(meta: meta) { await ctx.tokenize($0, addSpecial: false).count }
                    let msgs: [ChatMessage] = [.init(role: .system, content: "You are a friendly voice assistant."), .init(role: .user, content: text)]
                    let prompt = sel.template.render(msgs, addGenerationPrompt: true, thinking: .off, continueFinalAssistant: false)
                    var g = SamplingParams(); g.temperature = 0
                    let stats = try await ctx.completionInit(text: prompt, maxTokens: maxTokens, addSpecial: sel.template.addSpecial(forRendered: prompt), sampling: g)
                    var reply = ""
                    var dec = Utf8StreamDecoder()
                    var n = 0
                    while let t = await ctx.completionLoop(id: stats.id) { n += 1; reply += dec.append(t) }
                    reply += dec.flush()
                    replies.append(reply)
                    runs.append(["kv": k.rawValue, "reply": reply, "tokens": n, "report": ctx.loadReport.json, "template": sel.template.id])
                    try await Task.sleep(for: .milliseconds(500))   // let the context deinit before the next load
                }
                let a = Array(replies[0]), b = Array(replies[1])
                var lcp = 0
                while lcp < min(a.count, b.count), a[lcp] == b[lcp] { lcp += 1 }
                logger.info("[x05] kv_quality arch=\(meta.arch) lcp=\(lcp) f16=\(a.count) q8=\(b.count)")
                return ["arch": meta.arch, "model": (path as NSString).lastPathComponent, "runs": runs,
                        "commonPrefixChars": lcp, "f16Chars": a.count, "q8Chars": b.count, "identical": replies[0] == replies[1]] as [String: Any]
            }
        }
    }
}
#endif
