#if DEBUG
import Foundation

private let logger = VLog.logger("harness")

/// A07 harness commands: `llm_conversation`, `llm_parity`, `llm_swap`, `llm_history_window`, `llm_backend_probe`.
@MainActor
enum HarnessCommandsLLM {
    static let defaultPrompts = [
        "Hi, my name is Sam. Say hello in one sentence.",
        "What is a good name for a pet goldfish?",
        "Tell me one fun fact about the moon.",
        "Now give me a one line joke about cats.",
        "What was my name again?",
        "Recommend one book in one sentence.",
        "Why is the sky blue? Keep it short.",
        "Name two colors that go well with green.",
        "Say goodbye in a friendly way.",
        "Thanks, one last thing: what was the fun fact about?",
    ]

    /// Plays `prompts` as one conversation through `llm.streamResponse` (history built from the replies) and
    /// returns per-turn replies and prefix facts.
    static func conversation(_ llm: LocalLlamaProvider, prompts: [String], reuse: Bool, maxTokens: Int, greedy: Bool, coolSeconds: Int = 0) async throws -> [String: Any] {
        let savedSampling = llm.sampling
        let savedMax = llm.maxTokens
        let savedReuse = llm.prefixReuseEnabled
        defer { llm.setSampling(savedSampling, userSet: llm.samplingIsUserSet); llm.maxTokens = savedMax; llm.prefixReuseEnabled = savedReuse }
        var s = llm.sampling
        if greedy { s.temperature = 0; s.topK = 1; s.seed = 1 }
        s.maxTokens = maxTokens
        llm.setSampling(s, userSet: llm.samplingIsUserSet)
        llm.prefixReuseEnabled = reuse
        if let ctx = llm.context { await ctx.discardCheckpoints(); await ctx.invalidateKV() }
        var history: [ChatMessage] = []
        var turns: [[String: Any]] = []
        for p in prompts {
            // Optional cool-down: wait (up to coolSeconds) for thermal < serious so TTFT is measured un-throttled.
            var waited = 0
            while coolSeconds > 0, ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue, waited < coolSeconds {
                try await Task.sleep(nanoseconds: 1_000_000_000); waited += 1
            }
            history.append(ChatMessage(role: .user, content: p))
            var reply = ""
            for try await e in llm.streamResponse(messages: history, params: llm.sampling) {
                if case .token(let t) = e { reply += t }
            }
            let clean = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            history.append(ChatMessage(role: .assistant, content: clean))
            let st = llm.lastPrefix
            turns.append(["prompt": p, "reply": clean, "mode": st?.mode.rawValue ?? "", "reused": st?.reused ?? 0, "total": st?.tokens ?? 0,
                          "prefillMs": st?.ms ?? 0, "ttftMs": llm.lastTTFTms, "historyKept": llm.lastHistoryKept, "reason": llm.lastReason,
                          "coolWaitS": waited, "thermal": ProcessInfo.processInfo.thermalState.rawValue, "thermalLabel": thermalName(ProcessInfo.processInfo.thermalState)])
        }
        let ctx = llm.context
        let ckMB = Double(await ctx?.checkpointBytes ?? 0) / 1_048_576
        return ["turns": turns, "reuse": reuse, "supportsPrefixReuse": ctx?.supportsPrefixReuse ?? false,
                "recurrent": ctx?.isRecurrent ?? false, "checkpointMB": ckMB, "snapshots": await ctx?.snapshotCount ?? 0,
                "arch": llm.ggufMeta?.arch ?? "", "footprintMB": MemoryBudget.mb(MemoryBudget.footprint())]
    }

    static func thermalName(_ t: ProcessInfo.ThermalState) -> String {
        switch t { case .nominal: return "nominal"; case .fair: return "fair"; case .serious: return "serious"; case .critical: return "critical"; @unknown default: return "unknown" }
    }

    static let longPrompts = defaultPrompts + [
        "Give me one tip for sleeping better.",
        "What is the capital of Japan?",
        "Describe a rainy day in one sentence.",
        "Name a fruit that is red.",
        "What is two plus two?",
        "Tell me a short riddle.",
        "What was the first book you recommended?",
        "Say my name one more time.",
    ]

    static func ttftStats(_ turns: [[String: Any]]) -> [String: Any] {
        let v = turns.compactMap { $0["ttftMs"] as? Double }.filter { $0 >= 0 }.sorted()
        guard !v.isEmpty else { return [:] }
        func pct(_ p: Double) -> Double { v[min(v.count - 1, Int((Double(v.count) * p).rounded(.up)) - 1 < 0 ? 0 : min(v.count - 1, Int((Double(v.count) * p).rounded(.up)) - 1))] }
        return ["n": v.count, "p50": pct(0.5), "p95": pct(0.95), "max": v.last!, "min": v.first!]
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        // Multi-turn conversation straight through the provider (no STT/TTS). `model` swaps to that GGUF first
        // (hot swap) and back to the default afterwards.
        h.register("llm_conversation") { args in
            let llm = pipeline.llmManager.local
            let prompts = (args["prompts"] as? [String]) ?? ((args["long"] as? Bool) == true ? longPrompts : defaultPrompts)
            let maxTokens = (args["maxTokens"] as? Int) ?? 48
            let coolSeconds = (args["coolSeconds"] as? Int) ?? 0
            let reuse = (args["reuse"] as? Bool) ?? true
            let greedy = (args["greedy"] as? Bool) ?? false
            if let m = args["model"] as? String, m != "default" {
                let path = try HarnessCommandsGGUF.resolve(m)
                try await pipeline.llmManager.swapModel(path: path)
                defer { Task { @MainActor in if let d = ModelRegistry.llmModelPath { try? await pipeline.llmManager.swapModel(path: d) } } }
                var out = try await conversation(llm, prompts: prompts, reuse: reuse, maxTokens: maxTokens, greedy: greedy, coolSeconds: coolSeconds)
                out["ttft"] = ttftStats(out["turns"] as? [[String: Any]] ?? [])
                return out
            }
            guard llm.isModelLoaded else { throw HarnessError("llm not loaded") }
            var out = try await conversation(llm, prompts: prompts, reuse: reuse, maxTokens: maxTokens, greedy: greedy, coolSeconds: coolSeconds)
            out["ttft"] = ttftStats(out["turns"] as? [[String: Any]] ?? [])
            return out
        }

        // Temp-0 parity (R2): the replies with prefix reuse (checkpoint / seq_rm) must equal a full re-prefill.
        h.register("llm_parity") { args in
            let llm = pipeline.llmManager.local
            let prompts = (args["prompts"] as? [String]) ?? Array(defaultPrompts.prefix(4))
            let maxTokens = (args["maxTokens"] as? Int) ?? 40
            var restore: String?
            if let m = args["model"] as? String, m != "default" {
                try await pipeline.llmManager.swapModel(path: try HarnessCommandsGGUF.resolve(m))
                restore = ModelRegistry.llmModelPath
            }
            defer { if let restore { Task { @MainActor in try? await pipeline.llmManager.swapModel(path: restore) } } }
            guard llm.isModelLoaded else { throw HarnessError("llm not loaded") }
            let a = try await conversation(llm, prompts: prompts, reuse: true, maxTokens: maxTokens, greedy: true)
            let b = try await conversation(llm, prompts: prompts, reuse: false, maxTokens: maxTokens, greedy: true)
            let ta = a["turns"] as? [[String: Any]] ?? [], tb = b["turns"] as? [[String: Any]] ?? []
            var diffs: [[String: Any]] = []
            for i in 0..<min(ta.count, tb.count) where (ta[i]["reply"] as? String) != (tb[i]["reply"] as? String) {
                diffs.append(["turn": i, "reuse": ta[i]["reply"] ?? "", "full": tb[i]["reply"] ?? ""])
            }
            return ["equal": diffs.isEmpty, "diffs": diffs, "withReuse": a, "fullPrefill": b,
                    "modes": ta.map { "\($0["mode"] ?? "")" }, "arch": llm.ggufMeta?.arch ?? ""] as [String: Any]
        }

        // Hot swap: load each model in `models` in turn on the live provider; reports resident-context counts.
        h.register("llm_swap") { args in
            let llm = pipeline.llmManager.local
            let names = (args["models"] as? [String]) ?? []
            guard !names.isEmpty else { throw HarnessError("models required") }
            var steps: [[String: Any]] = []
            let swapsBefore = llm.swapCount
            for n in names {
                let path = try HarnessCommandsGGUF.resolve(n)
                let t0 = FileLogSink.monotonicMs()
                try await pipeline.llmManager.swapModel(path: path)
                steps.append(["model": n, "ms": FileLogSink.monotonicMs() - t0, "contexts": LlamaContext.liveContexts,
                              "peakContexts": LlamaContext.peakLiveContexts, "arch": llm.ggufMeta?.arch ?? "",
                              "footprintMB": MemoryBudget.mb(MemoryBudget.footprint()), "template": llm.template.id])
            }
            // Two overlapping swaps: the newest request wins and never two contexts are resident.
            var overlap: [String: Any] = [:]
            if (args["overlap"] as? Bool) == true, names.count >= 2 {
                let p1 = try HarnessCommandsGGUF.resolve(names[0]), p2 = try HarnessCommandsGGUF.resolve(names[1])
                let t1 = Task { @MainActor in do { try await pipeline.llmManager.swapModel(path: p1); return "loaded" } catch is CancellationError { return "superseded" } catch { return "error \(error)" } }
                let t2 = Task { @MainActor in do { try await pipeline.llmManager.swapModel(path: p2); return "loaded" } catch is CancellationError { return "superseded" } catch { return "error \(error)" } }
                overlap = ["first": await t1.value, "second": await t2.value, "contexts": LlamaContext.liveContexts,
                           "peakContexts": LlamaContext.peakLiveContexts, "template": llm.template.id]
            }
            return ["steps": steps, "overlap": overlap, "swaps": llm.swapCount - swapsBefore,
                    "peakContexts": LlamaContext.peakLiveContexts, "liveContexts": LlamaContext.liveContexts] as [String: Any]
        }

        h.register("llm_history_window") { args in
            let llm = pipeline.llmManager.local
            if let t = args["maxTurns"] as? Int { llm.historyWindow.maxTurns = max(1, t) }
            if let t = args["maxTokens"] as? Int { llm.historyWindow.maxTokens = max(16, t) }
            if let t = args["slackTurns"] as? Int { llm.historyWindow.slackTurns = max(0, t) }
            return ["maxTurns": llm.historyWindow.maxTurns, "maxTokens": llm.historyWindow.maxTokens, "slackTurns": llm.historyWindow.slackTurns]
        }

        h.register("llm_prefix_reuse") { args in
            let llm = pipeline.llmManager.local
            if let b = args["enabled"] as? Bool { llm.prefixReuseEnabled = b }
            return ["enabled": llm.prefixReuseEnabled]
        }

        // Drives the pipeline's event handling with a scripted backend (restart/continue/reasoning/route), in
        // the real pipeline with the real sentence buffer. Evidence for decision 8.
        h.register("llm_backend_probe") { args in
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let script = (args["script"] as? [String]) ?? ["tok:Hello there. ", "reasoning", "tok:How are", "reset:continue", "tok: you today? ", "route:remote", "reset:restart", "tok:Fresh start. ", "tok:All done."]
            let mock = ScriptedBackend(script: script)
            pipeline.llmManager.backendOverride = mock
            defer { pipeline.llmManager.backendOverride = nil }
            var spoken: [String] = []
            pipeline.segmentObserver = { spoken.append($0) }
            defer { pipeline.segmentObserver = nil }
            pipeline.resetChat()
            pipeline.debugInjectUtterance("probe")
            let start = Date()
            try await Task.sleep(for: .milliseconds(300))
            while Date().timeIntervalSince(start) < 30, !(pipeline.state == .listening || pipeline.state == .idle) { try await Task.sleep(for: .milliseconds(100)) }
            return ["spoken": spoken, "history": pipeline.conversationHistory.map { $0.text },
                    "reasoningSignals": pipeline.reasoningSignals, "restarts": pipeline.restartCount, "continues": pipeline.continueCount,
                    "routes": pipeline.routeLog, "state": "\(pipeline.state)"] as [String: Any]
        }
    }
}

/// Scripted `LLMBackend` (harness probe, tests): `tok:<text>`, `reasoning`, `route:<id>`, `reset:restart|continue`.
@MainActor
final class ScriptedBackend: LLMBackend {
    let script: [String]
    var received: [[ChatMessage]] = []
    var cancelled = 0
    var failWith: Error?
    var delayMs = 0
    nonisolated var backendID: String { "scripted" }
    var isReady: Bool { true }
    init(script: [String]) { self.script = script }

    func streamResponse(messages: [ChatMessage], params: SamplingParams, tools: [ToolSpec]) -> AsyncThrowingStream<LLMEvent, Error> {
        received.append(messages)
        let script = self.script, delay = delayMs, fail = failWith
        return AsyncThrowingStream { c in
            let t = Task {
                for line in script {
                    if Task.isCancelled { break }
                    if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                    if line.hasPrefix("tok:") { c.yield(.token(String(line.dropFirst(4)))) }
                    else if line == "reasoning" { c.yield(.reasoning) }
                    else if line.hasPrefix("route:") { c.yield(.routeChanged(to: String(line.dropFirst(6)))) }
                    else if line == "reset:restart" { c.yield(.reset(.restart)) }
                    else if line == "reset:continue" { c.yield(.reset(.continue)) }
                }
                if let fail { c.finish(throwing: fail) } else { c.finish() }
            }
            c.onTermination = { _ in t.cancel() }
        }
    }
    func cancel() { cancelled += 1 }
}
#endif
