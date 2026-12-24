#if DEBUG
import Foundation

private let logger = VLog.logger("harness")

/// V02 harness commands: `vision_load{on, path}`, `vision_describe{path, prompt, followups?}`,
/// `vision_parity{path, prompt, followup}`, `attach_image{path}`, `vision_state`.
@MainActor
enum HarnessCommandsVision {
    /// A fixture image: absolute, `dev/<file>` (Models dir) or relative to `Documents/harness/vision/`.
    static func fixtureURL(_ spec: String) -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if spec.hasPrefix("/") { return URL(fileURLWithPath: spec) }
        let inVision = docs.appendingPathComponent("harness/vision/\(spec)")
        if FileManager.default.fileExists(atPath: inVision.path) { return inVision }
        return docs.appendingPathComponent(spec)
    }

    static func loadImage(_ spec: String, maxSide: Int = VisionImageSize.request) throws -> VisionImage {
        let url = fixtureURL(spec)
        guard let img = VisionImage.load(contentsOf: url, maxSide: maxSide) else { throw HarnessError("cannot read image \(url.path)") }
        return img
    }

    static func state(_ llm: LocalLlamaProvider, pipeline: VoicePipeline) -> [String: Any] {
        var o: [String: Any] = ["loaded": llm.isVisionLoaded, "path": llm.visionPath ?? NSNull(),
                                "droppedByWarning": llm.visionDroppedByWarning, "pendingImages": pipeline.pendingImages.count,
                                "marker": MediaMarker.current, "encoderBufferBytesConstant": MemoryEstimator.visionEncoderBufferBytes, "footprintMB": MemoryBudget.mb(MemoryBudget.footprint())]
        if let v = llm.vision {
            o["gpu"] = v.useGPU
            o["mrope"] = v.decodesWithMRoPE
            o["loadMs"] = v.loadMs
            o["loadFootprintDeltaMB"] = v.loadFootprintDeltaMB
            o["encodeCount"] = v.encodeCount
            o["lastEncodeMs"] = v.lastEncodeMs
            o["lastEncodeTokens"] = v.lastEncodeTokens
            o["lastEncodeFootprintDeltaMB"] = v.lastEncodeFootprintDeltaMB
            o["firstEncodeFootprintDeltaMB"] = v.firstEncodeFootprintDeltaMB ?? NSNull()
        }
        if let st = llm.lastPrefix {
            o["lastPrefill"] = ["mode": st.mode.rawValue, "tokens": st.tokens, "imageTokens": st.imageTokens, "reused": st.reused,
                                "ms": st.ms, "chunks": st.chunks]
        }
        o["nCtx"] = llm.loadReport?.nCtx ?? 0
        return o
    }

    /// Plays `turns` (user text + optional image each) through `llm.streamResponse` at temperature 0.
    static func play(_ llm: LocalLlamaProvider, turns: [(text: String, image: VisionImage?)], reuse: Bool, maxTokens: Int) async throws -> [[String: Any]] {
        try await play(llm, turns: turns.map { ($0.text, $0.image.map { [$0] } ?? []) }, reuse: reuse, maxTokens: maxTokens)
    }

    static func play(_ llm: LocalLlamaProvider, turns: [(text: String, images: [VisionImage])], reuse: Bool, maxTokens: Int) async throws -> [[String: Any]] {
        let savedSampling = llm.sampling, savedReuse = llm.prefixReuseEnabled, savedPrefill = llm.moodPrefillOverride
        let savedPersona = llm.persona, savedSuffix = llm.protectedSuffix
        defer {
            llm.setSampling(savedSampling, userSet: llm.samplingIsUserSet); llm.prefixReuseEnabled = savedReuse
            llm.moodPrefillOverride = savedPrefill; llm.persona = savedPersona; llm.protectedSuffix = savedSuffix
        }
        var s = llm.sampling
        s.temperature = 0; s.topK = 1; s.seed = 1; s.maxTokens = maxTokens
        llm.setSampling(s, userSet: llm.samplingIsUserSet)
        llm.prefixReuseEnabled = reuse
        llm.moodPrefillOverride = false   // plain answers: no mood-tag stub for the content checks
        llm.persona = "You are a helpful assistant that looks at images. Answer in one short sentence."
        llm.protectedSuffix = ""
        llm.resetConversationState()
        if let ctx = llm.context { await ctx.discardCheckpoints(); await ctx.invalidateKV() }
        var history: [ChatMessage] = []
        var out: [[String: Any]] = []
        for (t, images) in turns {
            history.append(ChatMessage(role: .user, content: t, images: images))
            var reply = ""
            for try await e in llm.streamResponse(messages: history, params: llm.sampling) {
                if case .token(let tok) = e { reply += tok }
            }
            let clean = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            history.append(ChatMessage(role: .assistant, content: clean))
            let st = llm.lastPrefix
            out.append(["prompt": t, "answer": clean, "mode": st?.mode.rawValue ?? "", "reused": st?.reused ?? 0,
                        "tokens": st?.tokens ?? 0, "imageTokens": st?.imageTokens ?? 0, "prefillMs": st?.ms ?? 0,
                        "reason": llm.lastReason])
        }
        return out
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        h.registerState("vision") { [unowned pipeline] in state(pipeline.llmManager.local, pipeline: pipeline) }
        h.register("vision_state") { _ in state(pipeline.llmManager.local, pipeline: pipeline) }

        // vision_release_after_prefill {on: Bool}: the A/B for the projector release after a turn's prefill (continuous local mode); off = it stays resident.
        h.register("vision_release_after_prefill") { args in
            let on = (args["on"] as? Bool) ?? true
            pipeline.llmManager.local.releaseVisionAfterPrefill = on ? { pipeline.continuousFrames.active && SettingsStore.shared.llm.mode == .localOnly } : { false }
            return ["on": on]
        }
        // Loads (`on:true`, `path` = the projector GGUF) or frees (`on:false`) the projector of the loaded model.
        h.register("vision_load") { args in
            let llm = pipeline.llmManager.local
            if (args["on"] as? Bool) == false {
                await llm.unloadVision()
                var o = state(llm, pipeline: pipeline)
                // Freed Metal buffers are returned to the system about a second after the free: wait out that plateau.
                o["settledFootprintMB"] = MemoryBudget.mb(await MemoryBudget.settledFootprint(maxMs: 8000, stableReads: 20))
                return o
            }
            guard let spec = args["path"] as? String else { throw HarnessError("vision_load needs path (projector GGUF)") }
            let path = try HarnessCommandsGGUF.resolve(spec)
            guard FileManager.default.fileExists(atPath: path) else { throw HarnessError("projector not found: \(path)") }
            try await llm.loadVision(mmprojPath: path)
            var o = state(llm, pipeline: pipeline)
            o["settledFootprintMB"] = MemoryBudget.mb(await MemoryBudget.settledFootprint())
            return o
        }

        // One image + `prompt` at temperature 0, then each of `followups` as a text-only turn.
        h.register("vision_describe") { args in
            let llm = pipeline.llmManager.local
            guard let spec = args["path"] as? String else { throw HarnessError("vision_describe needs path") }
            let prompt = (args["prompt"] as? String) ?? "Describe this image."
            let follow = (args["followups"] as? [String]) ?? []
            let img = try loadImage(spec, maxSide: (args["maxSide"] as? Int) ?? VisionImageSize.request)
            guard await llm.ensureVision() else { throw HarnessError("vision is not loaded (vision_load first)") }
            // Peak footprint over the whole call (encode + prefill + decode with every other model resident).
            let sampler = MemoryBudget.PeakSampler()
            sampler.start()
            let turns = try await play(llm, turns: [(prompt, img)] + follow.map { ($0, nil) }, reuse: (args["reuse"] as? Bool) ?? true,
                                       maxTokens: (args["maxTokens"] as? Int) ?? 48)
            let peak = sampler.stop()
            let snap = MemoryBudget.snapshot()
            let ceiling = (snap["ceilingMB"] as? Double) ?? 0
            return ["image": spec, "width": img.width, "height": img.height, "answer": turns.first?["answer"] ?? "", "turns": turns,
                    "peakMB": MemoryBudget.mb(peak), "ceilingMB": ceiling,
                    "peakPctOfCeiling": ceiling > 0 ? (MemoryBudget.mb(peak) / ceiling * 1000).rounded() / 10 : 0,
                    "vision": state(llm, pipeline: pipeline)] as [String: Any]
        }

        // Turn 2 with checkpoint / seq_rm reuse must equal turn 2 after a full re-prefill (temperature 0).
        h.register("vision_parity") { args in
            let llm = pipeline.llmManager.local
            guard let spec = args["path"] as? String else { throw HarnessError("vision_parity needs path") }
            let prompt = (args["prompt"] as? String) ?? "What color is the shape?"
            let follow = (args["followup"] as? String) ?? "And what shape?"
            let img = try loadImage(spec)
            guard await llm.ensureVision() else { throw HarnessError("vision is not loaded (vision_load first)") }
            let tokens = (args["maxTokens"] as? Int) ?? 48
            let plan: [(text: String, image: VisionImage?)] = [(prompt, img), (follow, nil)]
            let reused = try await play(llm, turns: plan, reuse: true, maxTokens: tokens)
            let full = try await play(llm, turns: plan, reuse: false, maxTokens: tokens)
            let same = reused.map { $0["answer"] as? String } == full.map { $0["answer"] as? String }
            return ["reuse": reused, "full": full, "identical": same, "turn2Mode": reused.last?["mode"] ?? "",
                    "turn2Reused": reused.last?["reused"] ?? 0, "recurrent": llm.context?.isRecurrent ?? false] as [String: Any]
        }

        // A session of turns, each with its own optional image: `turns:[{text, image?}]`. Played with state reuse and
        // again with a full re-prefill every turn; the answers must be identical (temperature 0).
        h.register("vision_session") { args in
            let llm = pipeline.llmManager.local
            guard let raw = args["turns"] as? [[String: Any]], !raw.isEmpty else { throw HarnessError("vision_session needs turns") }
            let plan: [(text: String, image: VisionImage?)] = try raw.map { t in
                (t["text"] as? String ?? "", try (t["image"] as? String).map { try loadImage($0) })
            }
            guard await llm.ensureVision() else { throw HarnessError("vision is not loaded (vision_load first)") }
            let tokens = (args["maxTokens"] as? Int) ?? 32
            let reused = try await play(llm, turns: plan, reuse: true, maxTokens: tokens)
            let full = try await play(llm, turns: plan, reuse: false, maxTokens: tokens)
            return ["reuse": reused, "full": full, "identical": reused.map { $0["answer"] as? String } == full.map { $0["answer"] as? String },
                    "recurrent": llm.context?.isRecurrent ?? false] as [String: Any]
        }

        // Attaches the fixture to the NEXT user turn (consumed by `inject_transcript` / the next utterance).
        h.register("attach_image") { args in
            guard let spec = args["path"] as? String else { throw HarnessError("attach_image needs path") }
            let img = try loadImage(spec, maxSide: (args["maxSide"] as? Int) ?? VisionImageSize.request)
            pipeline.pendingImages.append(img)
            return ["id": img.id.uuidString, "width": img.width, "height": img.height, "pending": pipeline.pendingImages.count] as [String: Any]
        }
    }
}
#endif
