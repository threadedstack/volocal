#if DEBUG
import Foundation

private let logger = VLog.logger("gguf")

/// A04b harness commands: `gguf_info`, `gguf_select`, `gguf_probe`, `gguf_render`, `sentinel_*`.
@MainActor
enum HarnessCommandsGGUF {
    /// "default" | "dev/<file>" | "fixtures/<file>" | a path relative to Documents | absolute.
    static func resolve(_ spec: String?) throws -> String {
        guard let spec, spec != "default" else {
            guard let p = ModelRegistry.llmModelPath else { throw HarnessError("default model missing") }
            return p
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if spec.hasPrefix("/") { return spec }
        if spec.hasPrefix("dev/") { return ModelRegistry.modelsDirectory.appendingPathComponent(spec).path }
        if spec.hasPrefix("fixtures/") { return GGUFFixtures.directory.appendingPathComponent(String(spec.dropFirst(9))).path }
        return docs.appendingPathComponent(spec).path
    }

    /// Tokenizer for a path: the loaded context when it is the same file, otherwise a throw-away vocab-only load.
    static func tokenizer(for path: String, pipeline: VoicePipeline) throws -> LlamaContext {
        var o = LlamaLoadOptions()
        o.vocabOnly = true
        return try ModelSentinel.shared.guarded(op: "vocab-only", path: path) { try LlamaContext.create(path: path, options: o) }
    }

    static func metaJSON(_ m: GGUFMetadata) -> [String: Any] {
        ["name": m.name ?? "", "arch": m.arch, "nParams": m.nParams, "paramsLabel": m.paramsLabel, "sizeBytes": m.sizeBytes,
         "nCtxTrain": m.nCtxTrain, "bosToken": m.bosToken ?? "", "eosToken": m.eosToken ?? "",
         "hasTemplate": m.chatTemplate != nil, "templateChars": m.chatTemplate?.count ?? 0,
         "templateFingerprint": m.chatTemplate.map(GGUFTemplateRenderer.fingerprint) ?? "",
         "recommendedSampling": m.recommendedSampling, "tensorCount": m.tensorCount, "version": m.version]
    }

    static func selectionJSON(_ s: TemplateSelection) -> [String: Any] {
        var o: [String: Any] = [
            "templateId": s.template.id, "source": s.source, "ok": s.verdict.ok, "mismatch": s.mismatch,
            "markers": s.verdict.markers, "mismatched": s.verdict.mismatched, "textDelimiters": s.verdict.textDelimiters ?? [], "rejected": s.rejected,
            "thinkingPolicy": String(describing: s.template.thinkingPolicy), "stops": StopWords.collect(template: s.template),
        ]
        if let t = s.think { o["think"] = ["kwarg": t.kwarg ?? "", "offTail": t.offTail, "onTail": t.onTail, "offEnd": t.offEnd, "onEnd": t.onEnd] }
        return o
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        h.registerState("gguf") {
            let llm = pipeline.llmManager.local
            var o: [String: Any] = ["sentinel": ModelSentinel.shared.snapshot, "metaReads": GGUFInfoStore.shared.readCount]
            if let m = llm.ggufMeta { o["loaded"] = metaJSON(m) }
            if let s = llm.templateSelection { o["selection"] = selectionJSON(s) }
            o["autoTemplate"] = llm.autoTemplate
            return o
        }

        // Validator + metadata for any GGUF (cached; `reads` shows whether llama was touched).
        h.register("gguf_info") { args in
            let path = try resolve(args["model"] as? String)
            if args["fresh"] as? Bool == true { GGUFInfoStore.shared.forget(path: path) }   // force a real read
            let before = GGUFInfoStore.shared.readCount
            let t0 = FileLogSink.monotonicMs()
            let header = try GGUFValidator.validate(path: path)
            let meta = try GGUFInfoStore.shared.metadata(path: path)
            var o = metaJSON(meta)
            o["validated"] = true
            o["alignment"] = header.alignment
            o["dataOffset"] = header.dataOffset
            o["readsDuringCall"] = GGUFInfoStore.shared.readCount - before
            o["ms"] = FileLogSink.monotonicMs() - t0
            if args["withTemplate"] as? Bool == true { o["chatTemplate"] = meta.chatTemplate ?? "" }
            return o
        }

        // Template selection (and the R3-22 control-token check) for a model, optionally FORCING a preset.
        h.register("gguf_select") { args in
            let path = try resolve(args["model"] as? String)
            let meta = try GGUFInfoStore.shared.metadata(path: path)
            let ctx = try tokenizer(for: path, pipeline: pipeline)
            if let forced = args["templateId"] as? String, forced != "auto" {
                guard let t = ChatTemplates.preset(forced) else { throw HarnessError("unknown template \(forced)") }
                let v = await GGUFTemplateRenderer.verify(t, source: "forced-preset", modelTemplate: meta.chatTemplate) { await ctx.tokenize($0, addSpecial: false).count }
                GGUFInfoStore.shared.saveVerdict(v, path: path)
                logger.info("[gguf] forced template=\(forced) ok=\(v.ok) mismatched=\(v.mismatched.joined(separator: ","))")
                return ["forced": forced, "ok": v.ok, "markers": v.markers, "mismatched": v.mismatched, "textDelimiters": v.textDelimiters ?? [], "arch": meta.arch] as [String: Any]
            }
            let sel = await GGUFTemplateRenderer.select(meta: meta) { await ctx.tokenize($0, addSpecial: false).count }
            GGUFInfoStore.shared.saveVerdict(sel.verdict, path: path)
            var o = selectionJSON(sel)
            o["arch"] = meta.arch
            return o
        }

        // Render a conversation through the GGUF-selected template of any model on disk (no model load).
        h.register("gguf_render") { args in
            let path = try resolve(args["model"] as? String)
            let meta = try GGUFInfoStore.shared.metadata(path: path)
            let ctx = try tokenizer(for: path, pipeline: pipeline)
            let sel = await GGUFTemplateRenderer.select(meta: meta) { await ctx.tokenize($0, addSpecial: false).count }
            let mode = ThinkingMode(rawValue: (args["thinking"] as? String) ?? "off") ?? .off
            let raw = (args["messages"] as? [[String: Any]]) ?? []
            let msgs: [ChatMessage] = try raw.map { m in
                guard let r = (m["role"] as? String).flatMap(ChatMessage.Role.init(rawValue:)), let c = m["content"] as? String
                else { throw HarnessError("bad message \(m)") }
                return ChatMessage(role: r, content: c)
            }
            let msgsOrSample = msgs.isEmpty ? GGUFTemplateRenderer.sampleConversation : msgs
            let t = sel.template
            let prompt = t.render(msgsOrSample, addGenerationPrompt: (args["addGenerationPrompt"] as? Bool) ?? true,
                                  thinking: mode, continueFinalAssistant: (args["continueFinalAssistant"] as? Bool) ?? false)
            let addSpecial = t.addSpecial(forRendered: prompt)
            let ids = await ctx.tokenize(prompt, addSpecial: addSpecial)
            let bos = await ctx.bosTokenID
            var o = selectionJSON(sel)
            o["arch"] = meta.arch
            o["prompt"] = prompt
            o["thinking"] = mode.rawValue
            o["addSpecial"] = addSpecial
            o["tokenCount"] = ids.count
            o["firstToken"] = ids.first ?? -1
            o["bosTokenID"] = bos
            o["bosCount"] = bos >= 0 ? ids.filter { $0 == bos }.count : 0
            // Cross-check: a known-exact template must render identically through llama_chat_apply_template and Jinja.
            if let text = meta.chatTemplate, let g = t.gguf {
                var jin = g; jin.engine = .jinja
                let a = try? GGUFTemplateRenderer.applyLlama(text, msgsOrSample, addAssistant: true)
                let b = try? GGUFTemplateRenderer.render(jin, msgsOrSample, addGenerationPrompt: true, thinking: .off)
                o["llamaApplyAvailable"] = a != nil
                // Jinja renders the BOS text into the prompt; llama_chat_apply leaves it to the tokenizer.
                let bosText = g.bosToken
                let bNoBos = (b != nil && !bosText.isEmpty && b!.hasPrefix(bosText)) ? String(b!.dropFirst(bosText.count)) : b
                o["llamaEqualsJinja"] = a != nil && a == bNoBos
                if let a, let b, a != b { o["llamaApply"] = a; o["jinjaOff"] = b }
            }
            return o
        }

        // End-to-end per-architecture turn: a SEPARATE LLMManager loads `model`, picks its template from the GGUF
        // alone (no user choice), generates a reply and is released again. Evidence that the derived template
        // works with that model's own tokenizer and stop tokens.
        h.register("gguf_chat") { args in
            let path = try resolve(args["model"] as? String)
            let text = (args["text"] as? String) ?? "Say hello in one short sentence."
            let llm = LocalLlamaProvider()
            llm.maxTokens = (args["maxTokens"] as? Int) ?? 48
            llm.persona = (args["persona"] as? String) ?? "You are a friendly voice assistant. Answer in one short sentence."
            var o = LlamaLoadOptions()
            o.contextSize = 1024
            let t0 = FileLogSink.monotonicMs()
            try await llm.loadModel(path: path, options: o)
            let loadMs = FileLogSink.monotonicMs() - t0
            var reply = ""
            for await piece in llm.generate(history: [ConversationMessage(role: .user, text: text)]) { reply += piece }
            var out: [String: Any] = [
                "reply": reply, "reason": llm.lastReason, "tokens": llm.lastTokenCount, "loadMs": loadMs,
                "template": llm.template.id, "source": llm.templateSelection?.source ?? "",
                "verified": llm.templateSelection?.verdict.ok ?? false, "stops": llm.stopWords,
                "lastStopMatched": llm.lastStopMatched ?? "", "thinkStripped": llm.lastThinkStripped,
                "promptTail": String(llm.lastPrompt.suffix(160)), "promptHead": String(llm.lastPrompt.prefix(80)),
                "arch": llm.ggufMeta?.arch ?? "",
            ]
            if let m = llm.context { out["tokensPerSecond"] = llm.tokensPerSecond; out["nCtx"] = m.contextSize }
            llm.unloadModel()
            return out
        }

        // Hostile / handcrafted files: each must be rejected cleanly, never crash.
        h.register("gguf_probe") { args in
            let real = try? resolve(args["real"] as? String)
            let kinds = (args["kinds"] as? [String]) ?? GGUFFixtures.kinds
            var results: [[String: Any]] = []
            for k in kinds {
                let path = try GGUFFixtures.write(k, real: real)
                let t0 = FileLogSink.monotonicMs()
                var r: [String: Any] = ["kind": k]
                do {
                    let m = try GGUFMetadata.read(path: path)
                    r["accepted"] = true
                    r["arch"] = m.arch
                } catch {
                    r["accepted"] = false
                    r["error"] = (error as? GGUFError).map { "\($0)" } ?? error.localizedDescription
                    r["message"] = error.localizedDescription
                }
                r["ms"] = FileLogSink.monotonicMs() - t0
                logger.info("[gguf] probe kind=\(k) accepted=\(r["accepted"] as? Bool ?? false) error=\(r["error"] as? String ?? "-")")
                results.append(r)
            }
            return ["alive": true, "results": results, "sentinelPending": ModelSentinel.shared.pending != nil] as [String: Any]
        }

        // Untrusted-file sentinel (R3-24): leave a stale sentinel behind, then terminate/relaunch to count it.
        h.register("sentinel_state") { _ in ModelSentinel.shared.snapshot }
        h.register("sentinel_leave") { args in
            let path = try resolve(args["model"] as? String)
            ModelSentinel.shared.begin(op: (args["op"] as? String) ?? "reading-meta", path: path)
            return ["left": true, "path": path] as [String: Any]
        }
        h.register("sentinel_clear") { args in
            ModelSentinel.shared.clearVerdict(path: try (args["model"] as? String).map { try resolve($0) })
            return ModelSentinel.shared.snapshot
        }
    }
}
#endif
