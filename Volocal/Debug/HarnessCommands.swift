#if DEBUG
import AVFoundation
import FluidAudio
import Foundation
import UIKit

/// App-level harness commands. Feature modules add their own via `Harness.shared.register`.
@MainActor
enum HarnessCommands {
    private static var installed = false
    /// Turns begun and last history entry when the last `inject_transcript`/`inject_audio` started: `wait_turn` waits for
    /// a turn begun after it to end. Cleared by `wait_turn`, `reset_chat` and `seed_history`.
    static var harnessTurnMark: (turns: Int, lastID: UUID?)?
    static var savedSampling: (SamplingParams, Bool)?

    static func install(modelManager: UnifiedModelManager, pipeline: VoicePipeline, metrics: SystemMetrics) {
        guard !installed else { return }
        installed = true
        let h = Harness.shared
        HarnessCommandsCore.install(pipeline: pipeline)
        HarnessCommandsGGUF.install(pipeline: pipeline)
        HarnessCommandsSampling.install(pipeline: pipeline)
        HarnessCommandsMatrix.install(pipeline: pipeline)
        HarnessCommandsContext.install(pipeline: pipeline)
        HarnessCommandsCkpt.install(pipeline: pipeline)
        HarnessCommandsCatalog.install()
        HarnessCommandsHF.install()
        HarnessCommandsDownload.install()
        HarnessCommandsModels.install(pipeline: pipeline)
        HarnessCommandsLLM.install(pipeline: pipeline)
        HarnessCommandsBudget.install(pipeline: pipeline)
        HarnessCommandsBackground.install(pipeline: pipeline)
        HarnessCommandsCompact.install(pipeline: pipeline)
        HarnessCommandsRollup.install(pipeline: pipeline)
        HarnessCommandsPersona.install(pipeline: pipeline)
        HarnessCommandsRules.install(pipeline: pipeline)
        HarnessCommandsReset.install(pipeline: pipeline)
        HarnessCommandsFace.install(pipeline: pipeline)
        HarnessCommandsMood.install(pipeline: pipeline)
        HarnessCommandsGallery.install()
        HarnessCommandsVision.install(pipeline: pipeline)
        HarnessCommandsCamera.install(pipeline: pipeline)
        HarnessCommandsTools.install(pipeline: pipeline)
        HarnessCommandsTimeline.install(pipeline: pipeline)
        HarnessCommandsSearch.install(pipeline: pipeline)
        HarnessCommandsKnowledge.install(pipeline: pipeline)
        HarnessCommandsTurnFlow.install(pipeline: pipeline)
        HarnessCommandsPerception.install(pipeline: pipeline)

        // A06: generic settings access.
        h.register("set_setting") { args in
            guard let key = args["key"] as? String, let value = args["value"] else { throw SettingsError.badValue(key: "key", reason: "key and value are required") }
            try SettingsStore.shared.set(key: key, value: value)
            return SettingsStore.shared.json()
        }
        // R01: remote endpoint and mode shortcuts over `set_setting` (keys validated by SettingsStore.set).
        h.register("set_remote") { args in
            let store = SettingsStore.shared
            for (arg, key) in [("baseURL", "llm.remote.baseURL"), ("modelName", "llm.remote.modelName"), ("apiKey", "llm.remote.apiKey"),
                               ("timeoutSeconds", "llm.remote.timeoutSeconds"), ("serverType", "llm.remote.serverType")] {
                if let v = args[arg] { try store.set(key: key, value: v) }
            }
            return ["baseURL": store.llm.remote.baseURL, "modelName": store.llm.remote.modelName,
                    "timeoutSeconds": store.llm.remote.timeoutSeconds, "serverType": store.llm.remote.serverType.rawValue] as [String: Any]
        }
        // R03: the Settings > Remote "Test connection" action and the model list, over the stored remote config
        // (`probe:true` adds a 1-token completion).
        h.register("test_remote") { args in
            let store = SettingsStore.shared
            let r = await RemoteDiagnostics.testConnection(config: store.llm.remote, probe: (args["probe"] as? Bool) ?? false,
                                                           timeout: (args["timeout"] as? Double) ?? 8)
            return r.json
        }
        h.register("list_remote_models") { _ in
            let store = SettingsStore.shared
            let models = try await RemoteDiagnostics.listModels(config: store.llm.remote)
            return ["models": models.map { m -> [String: Any] in
                var o: [String: Any] = ["id": m.id]
                if let n = m.nCtx { o["nCtx"] = n }
                if let n = m.nCtxTrain { o["nCtxTrain"] = n }
                return o
            }] as [String: Any]
        }
        // R02: forget breaker/cancel history and clear the route chip (each device fallback case starts clean).
        h.register("reset_route") { _ in
            pipeline.llmManager.router.resetRouteHistory()
            RouteStatus.shared.set(.ok)
            return ["breakerOpen": pipeline.llmManager.router.breakerOpen]
        }
        h.register("set_llm_mode") { args in
            guard let m = args["mode"] else { throw SettingsError.badValue(key: "mode", reason: "mode is required") }
            try SettingsStore.shared.set(key: "llm.mode", value: m)
            return ["mode": SettingsStore.shared.llm.mode.rawValue]
        }
        h.register("get_settings") { _ in SettingsStore.shared.json() }
        // D06 sentinel plumbing (A06 owns the storage): simulate a load that never finished.
        h.register("settings_sentinel") { args in
            let store = SettingsStore.shared
            switch args["op"] as? String {
            case "begin": store.beginLoading(modelID: (args["modelID"] as? String) ?? store.activeModelID, staleLaunches: args["staleLaunches"] as? Int)
            case "end": store.endLoading()
            default: break
            }
            return ["sentinel": store.loadingModelSentinel.map { ["modelID": $0.modelID, "staleLaunches": $0.staleLaunches] } ?? [:]] as [String: Any]
        }
        h.registerState("settings") { SettingsStore.shared.json() }

        h.registerState("models") {
            var out: [String: Any] = ["allReady": modelManager.allModelsReady, "error": modelManager.error ?? "",
                                      "missingNotice": modelManager.missingNotice ?? "",
                                      "sttMissing": ModelRegistry.missingSTTFiles(in: ModelRegistry.sttDirectory),
                                      "ttsMissing": ModelRegistry.missingTTSFiles(repo: ModelRegistry.ttsRepoDirectory(base: ModelRegistry.ttsBaseDirectory)),
                                      "ttsStateful": PocketTtsStatefulModel.isInstalled(in: ModelRegistry.ttsRepoDirectory(base: ModelRegistry.ttsBaseDirectory)),
                                      "downloads": ModelDownloader.shared.downloads.map(\.json)]
            for (type, state) in modelManager.modelStates {
                out[type.rawValue] = String(describing: state)
            }
            return out
        }
        h.registerState("pipeline") {
            [
                "isReady": pipeline.isReady,
                "state": String(describing: pipeline.state),
                "loadingStatus": pipeline.loadingStatus ?? "",
                "error": pipeline.currentError ?? "",
                "currentTranscript": pipeline.currentTranscript,
                "partialTranscript": pipeline.partialTranscript,
                "currentResponse": pipeline.currentResponse,
                "lastAssistant": pipeline.conversationHistory.last(where: { $0.role == .assistant })?.text ?? "",
                "lastTTSInput": pipeline.ttsManager.lastNormalized,
                "lastAssistantRaw": pipeline.conversationHistory.last(where: { $0.role == .assistant })?.rawText ?? "",
                "phaseTrace": pipeline.phaseTrace.map { ["ms": $0.ms, "label": $0.label] as [String: Any] },
                "moodLog": pipeline.moodLog,
                "lastRawStream": pipeline.lastRawStream,
                "moodEvents": pipeline.moodEventCount,
                "moodFires": pipeline.moodFires.map { ["seg": $0.seg, "mood": $0.mood, "atMs": $0.atMs, "reason": $0.reason] as [String: Any] },
                "segmentsBegun": pipeline.segmentsBegun,
                "segmentsBegan": pipeline.beganLog.map { ["seg": $0.seg, "atMs": $0.atMs] as [String: Any] },
                "currentMood": pipeline.currentMood.map { "\($0.mood.rawValue):\($0.intensity)" } ?? "",
                "replacementCharCount": pipeline.conversationHistory.reduce(0) { $0 + $1.text.unicodeScalars.filter { $0 == "\u{FFFD}" }.count },
                "history": pipeline.conversationHistory.map { ["role": "\($0.role)", "text": $0.text] },
            ] as [String: Any]
        }
        h.registerState("metrics") {
            [
                "memoryMB": SystemMetrics.appMemoryMB(),
                "gpuMemoryMB": metrics.gpuMemoryMB,
                "cpuPercent": metrics.cpuPercent,
                "thermal": metrics.thermalStateLabel,
                "components": metrics.componentMemory,
            ] as [String: Any]
        }

        h.registerState("llm") {
            let llm = pipeline.llmManager.local
            var prefix: [String: Any] = [
                "reuseEnabled": llm.prefixReuseEnabled, "supportsPrefixReuse": llm.context?.supportsPrefixReuse ?? false,
                "recurrent": llm.context?.isRecurrent ?? false, "lastTTFTms": llm.lastTTFTms,
                "historyKept": llm.lastHistoryKept, "turns": llm.prefixTurns,
            ]
            if let st = llm.lastPrefix { prefix["lastMode"] = st.mode.rawValue; prefix["lastReused"] = st.reused; prefix["lastTotal"] = st.tokens }
            return [
                "backend": pipeline.llmManager.effectiveBackendID,
                "lastRoute": pipeline.llmManager.router.lastRoute,
                "route": ["fallbacks": pipeline.llmManager.router.fallbackCount,
                          "lastFallbackReason": pipeline.llmManager.router.lastFallbackReason ?? "",
                          "breakerOpen": pipeline.llmManager.router.breakerOpen,
                          "gapMs": pipeline.lastRouteGapMs ?? -1,
                          "chip": RouteStatus.shared.chipLabel(mode: SettingsStore.shared.llm.mode)] as [String: Any],
                "loadState": pipeline.llmManager.loadState.label,
                "loadedModel": pipeline.llmManager.loadedModelID ?? "",
                "backendReady": pipeline.llmManager.backend.isReady,
                "remote": pipeline.llmManager.remoteIfBuilt.map { r in
                    ["requests": r.requestCount, "connectMs": r.lastStats.connectMs, "ttftMs": r.lastStats.ttftMs, "tokens": r.lastStats.tokens,
                     "reasoningDeltas": r.lastStats.reasoningDeltas, "outcome": r.lastStats.outcome, "maxGapMs": r.lastStats.maxGapMs,
                     "usagePromptTokens": r.lastStats.usage?.promptTokens ?? NSNull()] as [String: Any]
                } ?? NSNull(),
                "activeRoute": pipeline.activeRoute,
                "prefix": prefix,
                "swapCount": llm.swapCount, "liveContexts": LlamaContext.liveContexts, "peakLiveContexts": LlamaContext.peakLiveContexts,
                "lastLoadMs": llm.lastLoadMs, "lastLoadFootprintMB": llm.lastLoadFootprintMB,
                "isModelLoaded": llm.isModelLoaded,
                "isGenerating": llm.isGenerating,
                "contextSize": llm.context?.contextSize ?? 0,
                "maxTokens": llm.maxTokens,
                "sampling": llm.sampling.json,
                "samplingIsUserSet": llm.samplingIsUserSet,
                "contextParams": llm.contextParams.json,
                "context": llm.loadReport?.json ?? NSNull(),
                "measuredResident": ResidentMeasurements.shared.all,
                "lastReason": llm.lastReason,
                "lastTokenCount": llm.lastTokenCount,
                "lastTurnID": llm.lastTurnID,
                "supersededCount": llm.supersededCount,
                "isInactive": llm.isInactive,
                "resignCount": llm.resignCount,
                "lastResignWaitMs": llm.lastResignWaitMs,
                "lastResignIdle": llm.lastResignIdle,
                "tokensPerSecond": llm.tokensPerSecond,
                "error": llm.error ?? "",
                "template": llm.template.id,
                "autoTemplate": llm.autoTemplate,
                "templateSource": llm.templateSelection?.source ?? "",
                "templateRenderFailures": GGUFTemplateRenderer.renderFailures,
                "lastTemplateRenderFailure": GGUFTemplateRenderer.lastRenderFailure,
                "templateVerified": llm.templateSelection?.verdict.ok ?? false,
                "thinking": llm.thinking.rawValue,
                "stopWords": llm.stopWords,
                "lastThinkStripped": llm.lastThinkStripped,
                "lastStopMatched": llm.lastStopMatched ?? "",
                "lastPromptChars": llm.lastPrompt.count,
                "lastPromptHash": String(llm.lastPrompt.utf8.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) }, radix: 16),
                "lastPromptTail": String(llm.lastPrompt.suffix(200)),
            ] as [String: Any]
        }
        // A02b: barge-in gate state and counters.
        h.registerState("barge") {
            let p = pipeline, a = pipeline.sharedAudio
            let now = CFAbsoluteTimeGetCurrent()
            let cfg = SettingsStore.shared.audio.bargeConfig
            return [
                "bargeIns": p.bargeIns, "selfInterrupts": p.selfInterrupts, "echoRejects": p.echoRejects, "tailKept": p.tailKept,
                "gateRejects": p.gateRejects, "lastGateReject": p.lastGateReject,
                "lastBargeLatencyMs": p.lastBargeLatencyMs ?? NSNull(),
                "lastGateInput": p.lastGateInput, "lastGateOutput": p.lastGateOutput, "lastGateThreshold": p.lastGateThreshold,
                "inputPeak": a.bridge.levels.inputPeak(window: cfg.inputWindowMs / 1000, at: now),
                "outputPeak": a.bridge.levels.outputPeak(window: cfg.outputWindowMs / 1000, at: now),
                "sinceTTSStartMs": a.lastSpeechStartAt > 0 ? (now - a.lastSpeechStartAt) * 1000 : NSNull(),
                "sinceRestartMs": a.lastRestartAt > 0 ? (now - a.lastRestartAt) * 1000 : NSNull(),
                "playerTapInstalled": a.isPlayerTapInstalled, "aecActive": a.aecActive,
                "noUserExpected": p.noUserExpected, "echoReturn": p.echoReturnLevel.map { $0 as Any } ?? NSNull(),
                "config": ["minWords": cfg.minWords, "inputFloor": cfg.inputFloor, "margin": cfg.margin, "graceMs": cfg.graceMs,
                           "outputWindowMs": cfg.outputWindowMs, "inputWindowMs": cfg.inputWindowMs],
            ] as [String: Any]
        }
        // A02b: turns the hardware echo canceller off/on (engine rebuild) so the phone speaker's real acoustic echo
        // reaches the mic uncancelled and the gate / echo guard can be proven against it on the real device.
        h.register("set_aec") { args in
            let enabled = (args["enabled"] as? Bool) ?? true
            let a = pipeline.sharedAudio
            a.voiceProcessingAllowed = enabled
            let ok = a.restartEngine(reason: "debug-aec-\(enabled)")
            return ["enabled": enabled, "aecActive": a.aecActive, "engineRunning": ok] as [String: Any]
        }
        // A02b: plays a long reply with the assistant's own output looped back into the STT input at `echoGain`
        // (default 0.25, an AEC-residual-like echo; 0 = silent mic). The mic is muted and isolated (no words, no levels), so no user speaks:
        // `noUser:true` (default) makes any accepted barge-in count as a self-interrupt. With a gain louder than the
        // output and `noUser:false` it is the positive control (a barge-in must be detected).
        h.register("level_trace") { args in
            let t = pipeline.sharedAudio.bridge.levels.trace(seconds: (args["seconds"] as? Double) ?? 4)
            return ["endMs": FileLogSink.monotonicMs(), "input": t.input.map { Double(($0 * 100).rounded() / 100) },
                    "output": t.output.map { Double(($0 * 100).rounded() / 100) }] as [String: Any]
        }
        h.register("self_interrupt_test") { args in
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let seconds = min(max((args["seconds"] as? Double) ?? 25, 5), 120)
            let gain = Float((args["echoGain"] as? Double) ?? 0.25)
            let noUser = (args["noUser"] as? Bool) ?? true
            let prompt = (args["text"] as? String) ?? "Tell me a long story about a lighthouse keeper and the storm, with at least ten sentences."
            let a = pipeline.sharedAudio
            if pipeline.state == .idle { pipeline.toggleListening() }
            try await Task.sleep(for: .milliseconds(500))
            let before = (self0: pipeline.selfInterrupts, barge: pipeline.bargeIns, echo: pipeline.echoRejects, gate: pipeline.gateRejects,
                          users: pipeline.conversationHistory.filter { $0.role == .user }.count)
            // Muted alone stops the room's words reaching the recogniser, but its LEVELS still reach the gate: a loud
            // room then clears the gate in the silent gaps of the reply (output 0, mic 0.3-0.5) and counts as a
            // self-interrupt. Isolated, the only input is the loopback of the reply itself.
            let wasIsolated = a.bridge.micIsolated
            a.bridge.micMuted = true
            a.bridge.micIsolated = true
            a.bridge.echoGain = gain
            pipeline.noUserExpected = noUser
            defer { a.bridge.echoGain = nil; a.bridge.micIsolated = wasIsolated; a.bridge.micMuted = false; pipeline.noUserExpected = false }
            pipeline.debugInjectUtterance(prompt)
            let t0 = Date()
            var spoke = false
            while Date().timeIntervalSince(t0) < seconds {
                try await Task.sleep(for: .milliseconds(200))
                if pipeline.state == .speaking { spoke = true }
                if spoke, pipeline.state == .listening { break }
            }
            // Let the echo's end-of-utterance arrive (and be rejected) after playback.
            try await Task.sleep(for: .seconds(3))
            let users = pipeline.conversationHistory.filter { $0.role == .user }.count
            return ["seconds": Date().timeIntervalSince(t0), "echoGain": gain, "noUser": noUser, "spoke": spoke,
                    "selfInterrupts": pipeline.selfInterrupts - before.self0, "bargeIns": pipeline.bargeIns - before.barge,
                    "echoRejects": pipeline.echoRejects - before.echo, "gateRejects": pipeline.gateRejects - before.gate,
                    "newUserTurns": users - before.users - 1,   // minus the injected prompt itself
                    "lastGateReject": pipeline.lastGateReject, "lastBargeLatencyMs": pipeline.lastBargeLatencyMs ?? NSNull(),
                    "pipelineState": String(describing: pipeline.state)] as [String: Any]
        }
        // A02a: audio engine/session robustness state.
        h.registerState("audio") {
            let a = pipeline.sharedAudio
            return [
                "aecActive": a.aecActive,
                "micPermission": a.micPermission.rawValue,
                "engineRunning": a.engineIsRunning,
                "inputCaptureActive": a.isInputCaptureActive,
                "inputTapInstalled": a.isInputTapInstalled,
                "restartCount": a.restartCount,
                "needsRestart": a.needsRestart,
                "playbackEpoch": a.playbackEpoch,
                "queuedBuffers": a.queuedBufferCount,
                "isReconfiguring": a.isReconfiguring,
                "isSpeaking": a.isSpeaking,
                "inputTapCount": a.bridge.inputTapCount,
                "input": a.bridge.levels.input,
                "output": a.bridge.levels.output,
                "poolFormat": a.bridge.poolFormat,
                "drops": a.bridge.drops,
                "streamDrops": a.bridge.streamDrops,
            ] as [String: Any]
        }
        h.registerState("memory") { MemoryBudget.snapshot() }
        // A00: footprint/available/ceiling/per-component deltas/boot peak. `peak:true` also samples
        // phys_footprint every 100 ms for `seconds` (default 0) and reports the high-water mark.
        h.register("memory") { args in
            var out = MemoryBudget.snapshot()
            if args["peak"] as? Bool == true {
                let seconds = min(max((args["seconds"] as? Double) ?? 0, 0), 120)
                let sampler = MemoryBudget.PeakSampler()
                sampler.start()
                defer { sampler.stop() }
                if seconds > 0 { try await Task.sleep(for: .milliseconds(Int(seconds * 1000))) }
                let p = sampler.stop()
                out["windowPeakMB"] = MemoryBudget.mb(p)
                out["windowSamples"] = sampler.sampleCount
            }
            return await HarnessCommandsMemory.augment(out, args: args, pipeline: pipeline)
        }
        HarnessCommandsMemory.install(pipeline: pipeline)
        // A01: LLM-layer overlap probe. Starts stream A, then (gapMs later) stream B on the same manager
        // without cancelling A first, and reports each stream's text and token count.
        h.register("llm_overlap") { args in
            let llm = pipeline.llmManager.local
            guard llm.isModelLoaded else { throw HarnessError("llm not loaded") }
            let a = (args["a"] as? String) ?? "Tell me a long story about a dragon named ZORBLAX."
            let b = (args["b"] as? String) ?? "Say the word banana three times."
            let gapMs = (args["gapMs"] as? Double) ?? 150
            let saved = llm.maxTokens
            llm.maxTokens = (args["maxTokens"] as? Int) ?? 64
            defer { llm.maxTokens = saved }
            var aText = "", bText = ""
            let streamA = llm.generate(history: [ConversationMessage(role: .user, text: a)])
            let aTask = Task { @MainActor in for await t in streamA { aText += t } }
            try await Task.sleep(for: .milliseconds(gapMs))
            let streamB = llm.generate(history: [ConversationMessage(role: .user, text: b)])
            for await t in streamB { bText += t }
            await aTask.value
            return ["a": aText, "b": bText, "bContainsA": !aText.isEmpty && bText.hasPrefix(aText),
                    "isGenerating": llm.isGenerating, "supersededCount": llm.supersededCount]
        }
        // A01 review: fires the real resign-active path (abort + wait for the in-flight decode) while a long
        // prefill is mid-chunk (`delayMs` after generate() starts), then simulates becoming active again.
        h.register("llm_resign_probe") { args in
            let llm = pipeline.llmManager.local
            guard llm.isModelLoaded else { throw HarnessError("llm not loaded") }
            guard !llm.isGenerating else { throw HarnessError("llm busy") }
            let delayMs = (args["delayMs"] as? Double) ?? 250
            let reps = (args["reps"] as? Int) ?? 150
            let body = String(repeating: "the quick brown fox jumps over the lazy dog. ", count: reps)
            let saved = llm.maxTokens
            llm.maxTokens = 32
            defer { llm.maxTokens = saved }
            let before = llm.resignCount
            var text = ""
            let stream = llm.generate(history: [ConversationMessage(role: .user, text: body + " Say hi.")])
            let consumer = Task { @MainActor in for await t in stream { text += t } }
            try await Task.sleep(for: .milliseconds(delayMs))
            let wasGenerating = llm.isGenerating
            llm.willResignActive()
            let waitMs = llm.lastResignWaitMs, idle = llm.lastResignIdle
            await consumer.value
            let reason = llm.lastReason
            let inactiveDuring = llm.isInactive
            // A turn requested while inactive must not start.
            let blocked = llm.generate(history: [ConversationMessage(role: .user, text: "hi")])
            var blockedText = ""
            for await t in blocked { blockedText += t }
            llm.didBecomeActive()
            return ["delayMs": delayMs, "wasGenerating": wasGenerating, "abortWaitMs": waitMs, "idle": idle,
                    "resigns": llm.resignCount - before, "lastReason": reason, "replyChars": text.count,
                    "inactiveDuring": inactiveDuring, "blockedTurnChars": blockedText.count,
                    "isGenerating": llm.isGenerating, "isInactiveAfter": llm.isInactive]
        }
        // A01: override persona / maxTokens on the live LLM manager (DEBUG; P01 / A05 later own these).
        h.register("llm_config") { args in
            let llm = pipeline.llmManager.local
            if let p = args["persona"] as? String { llm.persona = p }
            // greedy: true takes sampling out of the replies (a check that reads a reply for a fact); false puts back
            // the sampling, reply cap and user-set flag as they were before it, so it goes last in a restore.
            let greedy = args["greedy"] as? Bool
            if greedy == true, Self.savedSampling == nil { Self.savedSampling = (llm.sampling, llm.samplingIsUserSet) }
            if let m = args["maxTokens"] as? Int { llm.maxTokens = m }
            if greedy == true {
                var s = llm.sampling
                s.temperature = 0; s.topK = 1; s.seed = 1
                llm.setSampling(s, userSet: false)
            } else if greedy == false, let saved = Self.savedSampling {
                llm.restoreSampling(saved.0, userSet: saved.1)
                Self.savedSampling = nil
            }
            return ["maxTokens": llm.maxTokens, "personaChars": llm.persona.count, "temperature": llm.sampling.temperature, "userSet": llm.samplingIsUserSet]
        }
        // A02a: stops the engine like the OS does AND posts the interruption notification (began, then
        // ended+shouldResume), then asserts the input tap rate recovers and exactly one restart happened.
        h.register("simulate_interruption") { args in
            let a = pipeline.sharedAudio
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let holdMs = (args["holdMs"] as? Double) ?? 300
            let shouldResume = (args["shouldResume"] as? Bool) ?? true
            let failRecoveries = (args["failRecoveries"] as? Int) ?? 0
            a.debugFailRecoveries = failRecoveries
            let restarts0 = a.restartCount
            let stateBefore = String(describing: pipeline.state)
            a.debugStopEngineAbruptly()
            let session = AVAudioSession.sharedInstance()
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: session,
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
            try await Task.sleep(for: .milliseconds(holdMs))
            let stateDuring = String(describing: pipeline.state)
            var endInfo: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
            if shouldResume { endInfo[AVAudioSessionInterruptionOptionKey] = AVAudioSession.InterruptionOptions.shouldResume.rawValue }
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: session, userInfo: endInfo)
            if !shouldResume {
                // No automatic resume: the pipeline must stay interrupted until the user toggles.
                try await Task.sleep(for: .milliseconds(400))
                let stateAfterEnd = String(describing: pipeline.state)
                pipeline.toggleListening()
                var report = try await HarnessCommands.recoveryReport(pipeline: pipeline, restarts0: restarts0,
                                                                      stateBefore: stateBefore, stateDuring: stateDuring)
                report["stateAfterEndNoResume"] = stateAfterEnd
                return report
            }
            if failRecoveries > 0 {
                // Failed restart: stays interrupted, retries with backoff (0.5 s, 1 s, ...).
                try await Task.sleep(for: .milliseconds(300))
                let stateAfterFail = String(describing: pipeline.state)
                var report = try await HarnessCommands.recoveryReport(pipeline: pipeline, restarts0: restarts0,
                                                                      stateBefore: stateBefore, stateDuring: stateDuring)
                report["stateAfterFailedRestart"] = stateAfterFail
                return report
            }
            return try await HarnessCommands.recoveryReport(pipeline: pipeline, restarts0: restarts0,
                                                            stateBefore: stateBefore, stateDuring: stateDuring)
        }
        // G1 #9: a REAL route change. `overrideOutputAudioPort` makes the OS itself post
        // routeChangeNotification (reason .override); nothing is posted by the harness. Mid-speech use: run
        // `inject_transcript` first, then this. `port`: speaker | none. Reports the route before/after.
        h.register("route_override") { args in
            let a = pipeline.sharedAudio
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let session = AVAudioSession.sharedInstance()
            let port = (args["port"] as? String) ?? "speaker"
            let toSpeaker = port == "speaker"
            let routeBefore = session.currentRoute.outputs.map { $0.portType.rawValue }
            let restarts0 = a.restartCount
            let stateBefore = String(describing: pipeline.state)
            if port == "receiver" {          // OS moves the output Speaker -> Receiver (category option change)
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [])
            } else if port == "restore" {    // back to the production category (speaker)
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: SharedAudioEngine.sessionOptions)
            } else {
                try session.overrideOutputAudioPort(toSpeaker ? .speaker : .none)
            }
            try await Task.sleep(for: .milliseconds(300))
            let stateDuring = String(describing: pipeline.state)
            var report = try await HarnessCommands.recoveryReport(pipeline: pipeline, restarts0: restarts0,
                                                                  stateBefore: stateBefore, stateDuring: stateDuring)
            report["routeBefore"] = routeBefore
            report["routeAfter"] = session.currentRoute.outputs.map { $0.portType.rawValue }
            return report
        }
        // AU02-style real-route probe: report the live route; optionally prefer an input port type
        // (`prefer`: "bluetoothHFP" | "builtInMic" | "none") and watch the engine recover over `waitMs`.
        h.register("audio_route") { args in
            let a = pipeline.sharedAudio
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let before = a.routeSnapshot
            var out: [String: Any] = ["before": before]
            if let pref = args["prefer"] as? String {
                let restarts0 = a.restartCount
                let stateBefore = String(describing: pipeline.state)
                let map: [String: AVAudioSession.Port?] = ["bluetoothHFP": .bluetoothHFP, "builtInMic": .builtInMic, "none": nil]
                guard let t = map[pref] else { throw HarnessError("unknown prefer \(pref)") }
                do { try a.preferInput(portType: t) } catch { out["preferError"] = error.localizedDescription; out["after"] = a.routeSnapshot; return out }
                try await Task.sleep(for: .milliseconds(300))
                let stateDuring = String(describing: pipeline.state)
                out["recovery"] = try await HarnessCommands.recoveryReport(pipeline: pipeline, restarts0: restarts0,
                                                                          stateBefore: stateBefore, stateDuring: stateDuring)
            }
            out["after"] = a.routeSnapshot
            return out
        }
        h.register("simulate_route_change") { args in
            let a = pipeline.sharedAudio
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let restarts0 = a.restartCount
            let stateBefore = String(describing: pipeline.state)
            a.debugStopEngineAbruptly()
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            let stateDuring = String(describing: pipeline.state)
            return try await HarnessCommands.recoveryReport(pipeline: pipeline, restarts0: restarts0,
                                                            stateBefore: stateBefore, stateDuring: stateDuring)
        }
        // A02a: begin/end input capture `n` times (idempotent taps) and run `stopPlayback()` against a stopped
        // engine (it must never call play()). Any NSException would crash the app, so completing is the proof.
        h.register("audio_robustness") { args in
            let a = pipeline.sharedAudio
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let n = (args["n"] as? Int) ?? 5
            let savedContinuation = a.bridge.inputContinuation   // endInputCapture clears it
            var steps: [[String: Any]] = []
            for i in 0..<n {
                a.beginInputCapture(); a.beginInputCapture()   // second call must be a no-op
                let installed1 = a.isInputTapInstalled
                a.endInputCapture(); a.endInputCapture()
                steps.append(["i": i, "tapInstalledAfterBegin": installed1, "tapInstalledAfterEnd": a.isInputTapInstalled])
            }
            a.beginInputCapture()
            let epoch0 = a.playbackEpoch
            a.debugStopEngineAbruptly()
            a.stopPlayback(); a.stopPlayback()
            let epochBumped = a.playbackEpoch - epoch0
            let restartedOK = a.restartEngine(reason: "audio_robustness")
            a.stopPlayback()
            a.endInputCapture()
            if pipeline.state != .idle { a.beginInputCapture() }
            a.bridge.inputContinuation = savedContinuation
            return ["cycles": steps, "epochBumpedBy": epochBumped, "restartedOK": restartedOK,
                    "engineRunning": a.engineIsRunning, "tapInstalled": a.isInputTapInstalled]
        }
        h.register("download_models") { _ in
            Task { await modelManager.downloadAllModels() }
            return "started"
        }
        // A03: feed text through the UTF-8 stream decoder in odd byte chunks (cycled).
        h.register("token_stream_test") { args in
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            let chunking = (args["chunking"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? [1]
            let r = Utf8StreamDecoder.decode(Array(text.utf8), chunking: chunking)
            return [
                "out": r.text, "equal": r.text == text, "replacements": r.replacements,
                "chunks": r.chunks, "bytes": text.utf8.count,
                "normalized": TTSText.normalize(text),
            ] as [String: Any]
        }
        // M02: run MoodTagParser over `text` fed in `chunking` sizes (cycled); consecutive text events merge so
        // the output is identical across chunkings. `prefilled`/`expectTag` mirror resetForNewTurn.
        h.register("parse_test") { args in
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            let sizes = ((args["chunking"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? [1000]).map { max(1, $0) }
            var p = MoodTagParser(expectTag: (args["expectTag"] as? Bool) ?? true, prefilled: args["prefilled"] as? String)
            var raw: [ParsedChunk] = []
            let chars = Array(text)
            var i = 0, k = 0, fed = 0
            while i < chars.count {
                let n = sizes[k % sizes.count]; k += 1
                raw += p.feed(String(chars[i..<min(chars.count, i + n)]))
                i += n; fed += 1
            }
            raw += p.finish()
            var events: [[String: Any]] = []
            var clean = ""
            for c in raw {
                switch c {
                case let .text(t):
                    clean += t
                    if let prev = events.last?["text"] as? String { events[events.count - 1] = ["text": prev + t] }
                    else { events.append(["text": t]) }
                case let .mood(m, n):
                    events.append(["mood": m.rawValue, "intensity": n])
                }
            }
            return ["events": events, "clean": clean, "chunks": fed, "ttsText": TTSText.normalize(clean)] as [String: Any]
        }
        // A04: render a conversation with a template preset; with a loaded model also tokenizes the result
        // (parse_special=true) to prove the BOS count and that control markers are single tokens.
        // M01: the composed system prompt (persona + mood instruction, instruction last) and its token overhead.
        h.register("compose_prompt") { args in
            // P01: `personaId` (id or name) composes a saved persona; with no persona arguments the ACTIVE one.
            var name = (args["personaName"] as? String) ?? PromptComposer.defaultPersonaName
            var text = args["persona"] as? String
            if let k = args["personaId"] as? String {
                let p = try PersonaStore.shared.resolve(k)
                name = p.name; text = p.systemPrompt
            } else if text == nil && args["personaName"] == nil {
                let p = PersonaStore.shared.activePersona
                name = p.name; text = p.systemPrompt
            }
            var fitInfo: [String: Any]?
            var c = PromptComposer.compose(personaName: name, persona: text)
            if let n = args["fitNCtx"] as? Int {
                // P01: truncation to 25% of n_ctx measured with the LOADED model's real tokenizer (not a stand-in).
                guard let ctx = pipeline.llmManager.local.context else { throw HarnessError("no model loaded for fitNCtx") }
                let fitted = await PromptComposer.composeFitted(personaName: name, persona: text, nCtx: n, count: { await ctx.tokenCount($0) })
                c = fitted.composed
                fitInfo = ["nCtx": n, "limit": PromptComposer.personaTokenLimit(nCtx: n), "truncated": fitted.truncated, "personaTokens": fitted.personaTokens]
            }
            // The instruction the app sends: with tools on offer the composer rewrites its lead (`PromptComposer.suffix`).
            let sent = PromptComposer.suffix(c.suffix, tools: pipeline.toolRegistry.enabledSpecs().map(\.forLocal))
            let instruction = sent.hasPrefix(PromptComposer.separator) ? String(sent.dropFirst(PromptComposer.separator.count)) : sent
            var out: [String: Any] = [
                "prompt": c.persona + sent, "persona": c.persona, "instruction": instruction,
                "endsWithInstruction": (c.persona + sent).hasSuffix(instruction), "chars": (c.persona + sent).count,
                "moodsListed": Mood.allCases.filter { c.instruction.range(of: "\\b\($0.rawValue)\\b", options: .regularExpression) != nil }.map(\.rawValue),
                "moodCount": Mood.allCases.count,
            ]
            if let f = fitInfo { out["fit"] = f }
            if args["apply"] as? Bool == true { pipeline.llmManager.applyPrompt(c) }
            if let t = await pipeline.llmManager.measurePrompt() {
                out["tokens"] = t.tokens; out["instructionTokens"] = t.instructionTokens
            }
            return out
        }
        // last_remote_body {raw?}: the newest remote chat request exactly as sent (image data URLs shortened unless raw).
        // `decision: true`: the newest decision request (the report's step one) instead of the newest turn request.
        h.register("last_remote_body") { args in
            let remote = pipeline.llmManager.remoteIfBuilt
            guard let d = (args["decision"] as? Bool) == true ? remote?.debugLastDecisionBody : remote?.debugLastRequestBody, var s = String(data: d, encoding: .utf8) else { throw HarnessError("no remote request yet") }
            // `raw: true`: the images in full (saved off the device by the profiling script).
            if (args["raw"] as? Bool) == true { return ["body": s] }
            if let re = try? NSRegularExpression(pattern: "data:image/[a-z]+;base64,[A-Za-z0-9+/=]+") { s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "data:image/jpeg;base64,IMG") }
            return ["body": s]
        }
        h.register("last_prompt") { _ in ["lastPrompt": pipeline.llmManager.local.lastPrompt] }
        h.register("render_prompt") { args in
            // `preview: true` (S02): the sample conversation of the Brain tab through the template and thinking mode in force now,
            // the text the screen shows as `brain.template.preview`.
            let live = (args["preview"] as? Bool) == true
            let id = live ? pipeline.llmManager.local.template.id : (args["templateId"] as? String) ?? ChatTemplates.defaultID
            let t: ChatTemplate
            if live {
                t = pipeline.llmManager.local.template
            } else if id == ChatTemplates.ggufID || id == "auto" {   // A04b: the loaded model's GGUF-derived template
                guard let sel = pipeline.llmManager.local.templateSelection else { throw HarnessError("no GGUF template selected (model not loaded)") }
                t = sel.template
            } else {
                guard let p = ChatTemplates.preset(id) else { throw HarnessError("unknown template \(id)") }
                t = p
            }
            let mode = live ? pipeline.llmManager.local.thinking : ThinkingMode(rawValue: (args["thinking"] as? String) ?? "off") ?? .off
            let raw = (args["messages"] as? [[String: Any]]) ?? []
            var msgs = BrainSettingsModel.previewMessages
            if !live {
                msgs = try raw.map { m in
                    guard let r = (m["role"] as? String).flatMap(ChatMessage.Role.init(rawValue:)), let c = m["content"] as? String
                    else { throw HarnessError("bad message \(m)") }
                    return ChatMessage(role: r, content: c)
                }
            }
            let prompt = t.render(msgs, addGenerationPrompt: (args["addGenerationPrompt"] as? Bool) ?? true,
                                  thinking: mode, continueFinalAssistant: (args["continueFinalAssistant"] as? Bool) ?? false)
            let stops = StopWords.collect(template: t)
            let addSpecial = t.addSpecial(forRendered: prompt)
            VLog.logger("tmpl").info("[tmpl] id=\(t.id) thinking=\(mode.rawValue) stops=[\(stops.joined(separator: ","))]")
            var out: [String: Any] = [
                "prompt": prompt, "templateId": t.id, "thinking": mode.rawValue, "stops": stops,
                "addSpecial": addSpecial,
                "emptyThinkCount": prompt.components(separatedBy: ThinkingPolicy.emptyThinkBlock).count - 1,
            ]
            if let ctx = pipeline.llmManager.local.context {
                let ids = await ctx.tokenize(prompt, addSpecial: addSpecial)
                let bos = await ctx.bosTokenID
                out["tokenCount"] = ids.count
                out["firstToken"] = ids.first ?? -1
                out["bosTokenID"] = bos
                out["bosCount"] = bos >= 0 ? ids.filter { $0 == bos }.count : 0
                var markers: [String: Int] = [:]
                for m in ["<|im_start|>", "<|im_end|>", "<|eot_id|>", "<start_of_turn>", "<end_of_turn>", "<|start_header_id|>"]
                where prompt.contains(m) {
                    markers[m] = await ctx.tokenize(m, addSpecial: false).count
                }
                out["controlMarkerTokenCounts"] = markers
            }
            return out
        }
        // A04: switch the live template preset / thinking mode (A06/S02 replace this with real settings).
        h.register("set_template") { args in
            let llm = pipeline.llmManager.local
            if let id = args["templateId"] as? String {
                if id == "auto" || id == ChatTemplates.ggufID {
                    await llm.selectGGUFTemplate()   // back to the GGUF-derived template (A04b)
                } else {
                    guard let t = ChatTemplates.preset(id) else { throw HarnessError("unknown template \(id)") }
                    llm.template = t
                    llm.autoTemplate = false
                }
            }
            if let m = (args["thinking"] as? String).flatMap(ThinkingMode.init(rawValue:)) { llm.thinking = m }
            return ["templateId": llm.template.id, "thinking": llm.thinking.rawValue, "stops": llm.stopWords] as [String: Any]
        }
        // A04: ThinkFilter / StopWordMatcher over a text in odd chunk sizes.
        h.register("think_filter_test") { args in
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            let chunking = (args["chunking"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? [1]
            let r = ThinkFilter.run(text, chunking: chunking)
            var out: [String: Any] = ["out": r.text, "stripped": r.stripped, "blocks": r.blocks]
            if let stops = args["stops"] as? [String] {
                var m = StopWordMatcher(stops)
                var emitted = ""
                for ch in text { emitted += m.feed(String(ch)) }
                emitted += m.flush()
                out["stopOut"] = emitted
                out["stopMatched"] = m.matched ?? ""
            }
            return out
        }
        h.register("inject_transcript") { args in
            guard let text = args["text"] as? String else { throw HarnessError("missing text") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            harnessTurnMark = (pipeline.debugTurnsBegun, pipeline.conversationHistory.last?.id)
            pipeline.debugInjectUtterance(text)
            return "injected"
        }
        // mic_isolate{on}: the real microphone reaches nothing (no words, no levels); injected audio is the only
        // input. For checks that are not about acoustics, so speech in the room cannot take part in them.
        h.register("mic_isolate") { args in
            let on = (args["on"] as? Bool) ?? true
            pipeline.sharedAudio.bridge.micIsolated = on
            return ["isolated": on]
        }
        // Feeds a WAV/AIFF from the app container (path relative to Documents) into the live
        // STT input stream at real-time pace, as if spoken into the mic. Starts listening if idle.
        h.register("inject_audio") { args in
            guard let rel = args["path"] as? String else { throw HarnessError("missing path") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            harnessTurnMark = (pipeline.debugTurnsBegun, pipeline.conversationHistory.last?.id)
            return try await injectAudio(pipeline: pipeline, rel: rel)
        }
        // Removes a file a check put in Documents (`device.sh put`). The path is relative to Documents and may not leave it.
        h.register("remove_file") { args in
            guard let rel = args["path"] as? String, !rel.isEmpty else { throw HarnessError("missing path") }
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].standardizedFileURL
            let url = docs.appendingPathComponent(rel).standardizedFileURL
            guard !rel.hasPrefix("/"), url.path.hasPrefix(docs.path + "/") else { throw HarnessError("remove_file: \(rel) is outside Documents") }
            guard FileManager.default.fileExists(atPath: url.path) else { return ["removed": false, "path": rel] as [String: Any] }
            try FileManager.default.removeItem(at: url)
            return ["removed": true, "path": rel] as [String: Any]
        }
        // A02b: a quiet user who starts speaking inside the post-playback tail (playback already over, first ASR
        // partial <600 ms after it) must keep the turn. Deterministic, no retry-until-hit: the assistant "reply" is
        // ONE pre-rendered speech-level buffer scheduled through the real playback path (`scheduleTTSBuffer`), so
        // its end time is known exactly when it is scheduled (streamed TTS chunks make it unknowable). (1) calibrate
        // the ASR first-partial latency L of the utterance under playback load (`calibrations` runs, median);
        // (2) run `trials` trials, each exactly once, starting the injection at playbackEnd - (L - targetMs) so the
        // first partial is predicted `targetMs` (default 300, the middle of the 600 ms window) after playback end.
        // Every trial must start its utterance inside the tail window (measured first-partial offset 0...600 ms after
        // playback end, log `[barge] utterance start ... tailOnly=true`), keep the turn (landed, no echo drop, no
        // barge-in). `tailKept` counts EchoGuard rescues (EOU whose gate never passed, kept by the 600 ms tail rule).
        // With `requireTailKept: true` every trial must also be kept by that rescue (a user quieter than the gate floor),
        // which proves the EchoGuard tail path itself and not the gate passing late. `trialsPassed == trials` is the pass condition.
        h.register("tail_turn_test") { args in
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            guard let rel = args["path"] as? String else { throw HarnessError("missing path") }
            let expect = ((args["expect"] as? String) ?? "").lowercased()
            let replySeconds = (args["replySeconds"] as? Double) ?? 1.5
            let calibrations = (args["calibrations"] as? Int) ?? 3
            let trials = (args["trials"] as? Int) ?? 3
            let targetMs = (args["targetMs"] as? Double) ?? 300
            let requireTailKept = (args["requireTailKept"] as? Bool) ?? false
            let gain = Float((args["gain"] as? Double) ?? 0.3)   // a quiet user: the barge-in gate rejects it
            let a = pipeline.sharedAudio
            let before = (tail: pipeline.tailKept, echo: pipeline.echoRejects, barge: pipeline.bargeIns, self0: pipeline.selfInterrupts)
            func reply(_ seconds: Double) -> [Float] {   // voiced-speech-like: 140 Hz harmonics, syllable envelope, peak ~0.35
                let sr = a.ttsFormat.sampleRate
                return (0..<Int(seconds * sr)).map { i in
                    let t = Double(i) / sr
                    let env = 0.55 + 0.45 * sin(2 * .pi * 4 * t)
                    var v = 0.0
                    for k in 1...6 { v += sin(2 * .pi * 140 * Double(k) * t) / Double(k) }
                    return Float(0.2 * env * v)
                }
            }
            @MainActor func prepare() async throws {
                pipeline.resetChat()
                if pipeline.state == .idle { pipeline.toggleListening() }
                try await Task.sleep(for: .seconds(1))
                a.bridge.micMuted = true
            }
            // 1. calibration under playback load
            var latencies: [Double] = []
            for _ in 0..<calibrations {
                try await prepare()
                a.scheduleTTSBuffer(reply(4))
                let partial0 = pipeline.firstPartialAt
                let start = CFAbsoluteTimeGetCurrent()
                let injection = Task { @MainActor in try await injectAudio(pipeline: pipeline, rel: rel, gain: gain) }
                let w0 = Date()
                while pipeline.firstPartialAt == partial0, Date().timeIntervalSince(w0) < 8 { try await Task.sleep(for: .milliseconds(5)) }
                if pipeline.firstPartialAt != partial0 { latencies.append((pipeline.firstPartialAt - start) * 1000) }
                _ = try await injection.value
                pipeline.ttsManager.stop()
            }
            guard !latencies.isEmpty else { throw HarnessError("calibration: ASR produced no partial") }
            let median = latencies.sorted()[latencies.count / 2]
            let lead = median - targetMs
            // 2. trials, each exactly once
            var results: [[String: Any]] = []
            var passed = 0
            for trial in 0..<trials {
                try await prepare()
                let tail0 = pipeline.tailKept, users0 = pipeline.conversationHistory.filter { $0.role == .user }.count
                let barge0 = pipeline.bargeIns, echo0 = pipeline.echoRejects, rej0 = pipeline.gateRejects
                let partial0 = pipeline.firstPartialAt
                a.scheduleTTSBuffer(reply(replySeconds))
                let plannedEnd = a.estimatedPlaybackEnd
                let injectTime = plannedEnd - lead / 1000
                while CFAbsoluteTimeGetCurrent() < injectTime - 0.003 { try await Task.sleep(for: .milliseconds(1)) }
                let injectAt = CFAbsoluteTimeGetCurrent()
                _ = try await injectAudio(pipeline: pipeline, rel: rel, gain: gain)
                try await Task.sleep(for: .seconds(2.5))
                let landed = pipeline.conversationHistory.contains { $0.role == .user && $0.text.lowercased().contains(expect) }
                let kept = pipeline.tailKept - tail0
                let partialAt = pipeline.firstPartialAt
                let offset: Any = partialAt != partial0 ? Int((partialAt - plannedEnd) * 1000) : NSNull()
                let inTail: Bool = { if let o = offset as? Int { return o >= 0 && o <= Int(EchoGuard.tailMs) } else { return false } }()
                let ok = landed && inTail && pipeline.bargeIns == barge0 && pipeline.echoRejects == echo0
                    && (!requireTailKept || kept >= 1)
                if ok { passed += 1 }
                results.append(["trial": trial, "tailKept": kept, "turnLanded": landed, "inTailWindow": inTail, "ok": ok,
                                "gateRejects": pipeline.gateRejects - rej0,
                                "partialMsAfterPlaybackEnd": offset,
                                "injectMsBeforePlaybackEnd": Int((plannedEnd - injectAt) * 1000),
                                "echoRejects": pipeline.echoRejects - echo0,
                                "newUserTurns": pipeline.conversationHistory.filter { $0.role == .user }.count - users0])
            }
            pipeline.resetChat()
            return ["calibrationMs": latencies.map { Int($0) }, "calibrationMedianMs": Int(median), "leadMs": Int(lead), "targetMs": targetMs,
                    "replySeconds": replySeconds, "requireTailKept": requireTailKept, "trials": trials, "trialsPassed": passed, "trialResults": results, "gain": gain,
                    "tailKept": pipeline.tailKept - before.tail, "turnLanded": passed == trials,
                    "echoRejects": pipeline.echoRejects - before.echo, "bargeIns": pipeline.bargeIns - before.barge,
                    "selfInterrupts": pipeline.selfInterrupts - before.self0] as [String: Any]
        }
        // A02b real-hardware runs: blocks until the phone is mid-way through a continuous TTS burst, so a Mac `say`
        // started right after this returns cannot land in a no-barge grace window (grace restarts with every burst
        // that begins after a >0.5 s playback gap). Precondition wait only: the run itself happens once.
        // Returns when the assistant is speaking and the current burst is at least `minBurstMs` old (past the grace).
        h.register("wait_burst") { args in
            let timeout = (args["timeout"] as? Double) ?? 90
            let minBurst = (args["minBurstMs"] as? Double) ?? 1300
            let a = pipeline.sharedAudio
            let start = Date()
            while Date().timeIntervalSince(start) < timeout {
                let now = CFAbsoluteTimeGetCurrent()
                let burst = (now - a.lastSpeechStartAt) * 1000
                if pipeline.state == .speaking, a.isSpeaking, burst >= minBurst {
                    return ["burstMs": Int(burst)] as [String: Any]
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw HarnessError("timeout waiting for a continuous burst; state=\(pipeline.state)")
        }
        h.register("wait_history") { args in
            let count = (args["count"] as? Int) ?? 2
            let timeout = (args["timeout"] as? Double) ?? 60
            let start = Date()
            while Date().timeIntervalSince(start) < timeout {
                if pipeline.conversationHistory.count >= count,
                   pipeline.state == .listening || pipeline.state == .idle {
                    return pipeline.conversationHistory.map { ["role": "\($0.role)", "text": $0.text] }
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw HarnessError("timeout: history=\(pipeline.conversationHistory.count) state=\(pipeline.state)")
        }
        // G1 #8: speaks `text` through the real TTS path (no LLM) and reports the outcome. `background:true`
        // is driven from the Mac with devicectl (launching another app mid-speech).
        h.register("tts_speak") { args in
            let tts = pipeline.ttsManager
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let text = (args["text"] as? String) ?? String(repeating: "The quick brown fox jumps over the lazy dog while the sun sets slowly behind the hills. ", count: 4)
            let t0 = CFAbsoluteTimeGetCurrent()
            await tts.speak(text)
            return ["ms": Int((CFAbsoluteTimeGetCurrent() - t0) * 1000), "error": tts.error ?? "",
                    "isSpeaking": tts.isSpeaking, "failureCount": tts.failureCount,
                    "suppressedCount": tts.suppressedCount, "inactive": tts.isInactive]
        }
        // Audio diagnostics: speaks `text` (optionally during an LLM turn: `llm:"prompt"`) while capturing the exact PCM
        // handed to the player node; writes Documents/harness/tts_capture.wav (24 kHz mono f32) and reports stats.
        h.register("tts_capture") { args in
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            if let b = args["loudnessBypass"] as? Bool { pipeline.sharedAudio.debugLoudnessBypass = b }
            let text = (args["text"] as? String) ?? "The quick brown fox jumps over the lazy dog while the sun sets slowly behind the hills."
            let a = pipeline.sharedAudio
            pipeline.debugSerialTTS = (args["serial"] as? Bool) ?? false
            a.startCapture()
            a.resetPlaybackStats()
            let t0 = CFAbsoluteTimeGetCurrent()
            if let q = args["llm"] as? String {
                pipeline.debugInjectUtterance(q)
                let start = Date()
                try await Task.sleep(for: .milliseconds(300))
                while Date().timeIntervalSince(start) < 90 {
                    if pipeline.state == .listening || pipeline.state == .idle { break }
                    try await Task.sleep(for: .milliseconds(200))
                }
            } else if (args["llm"] as? Bool) == true {
                // The fixed `text` goes through the real reply path while the local model decodes (speech competing with decode).
                let local = pipeline.llmManager.local
                guard local.isModelLoaded else { throw HarnessError("llm not loaded") }
                let savedMax = local.maxTokens
                local.maxTokens = 400
                let load = Task { @MainActor in
                    for await _ in local.generate(history: [ConversationMessage(role: .user, text: "Tell me a long story about a dragon who bakes bread.")]) {}
                }
                pipeline.debugInjectAssistant(text, chunk: 0)
                let start = Date()
                try await Task.sleep(for: .milliseconds(300))
                while Date().timeIntervalSince(start) < 90 {
                    if pipeline.state == .listening || pipeline.state == .idle { break }
                    try await Task.sleep(for: .milliseconds(200))
                }
                load.cancel()
                local.maxTokens = savedMax
            } else {
                await pipeline.ttsManager.speak(text)
            }
            let wall = CFAbsoluteTimeGetCurrent() - t0
            // The tails of the effect and the time-stretch are still on their way to the mixer when the turn ends: capture until they have played.
            let drainStart = Date()
            while !a.postCaptureIsQuiet(lastSeconds: 0.4), Date().timeIntervalSince(drainStart) < 5 { try await Task.sleep(for: .milliseconds(50)) }
            let cap = a.stopCapture()
            let sr = a.ttsFormat.sampleRate
            let peak = cap.pcm.reduce(Float(0)) { max($0, abs($1)) }
            let clipped = cap.pcm.filter { abs($0) >= 0.999 }.count
            var gaps: [Double] = []   // wall-clock gap between chunk arrivals minus the audio duration of the previous chunk
            for i in 1..<max(cap.chunks.count, 1) {
                gaps.append((cap.chunks[i].t - cap.chunks[i - 1].t) - Double(cap.chunks[i - 1].n) / sr)
            }
            let underruns = gaps.filter { $0 > 0.01 }
            try HarnessCommandsVoice.writeWav(cap.pcm, sampleRate: sr, name: "tts_capture")
            try HarnessCommandsVoice.writeWav(cap.post, sampleRate: sr, name: "tts_capture_post")   // the post-chain capture (24 kHz), after the chain
            try HarnessCommandsVoice.writeWav(cap.chain, sampleRate: sr, name: "tts_capture_chain")   // the loudness stage's input: the chain at unity level (24 kHz)
            let postPeak = cap.post.reduce(Float(0)) { max($0, abs($1)) }
            let ls = a.loudnessStats
            let loudness: [String: Any] = ["speechBlocks": ls.speechBlocks, "limitedSamples": ls.limitedSamples, "clippedSamples": ls.clippedSamples,
                                           "totalSamples": ls.totalSamples, "maxReductionDb": ls.maxReductionDb, "minGainDb": ls.minGainDb,
                                           "maxGainDb": ls.maxGainDb, "levelDb": ls.levelDb, "peak": ls.peak, "targetDb": Loudness.targetDb,
                                           "limiterCeiling": Loudness.limiterCeiling]
            return ["loudness": loudness, "loudnessRender": a.debugLoudnessRender, "loudnessBypass": a.debugLoudnessBypass, "thermal": metrics.thermalStateLabel, "chainSamples": cap.chain.count, "postPeak": postPeak, "postSamples": cap.post.count, "postTapRate": cap.postRate,
                    "companionEffect": a.companionEffect, "breathing": a.breathing,
                    "wallS": wall, "pcmSamples": cap.pcm.count, "audioS": Double(cap.pcm.count) / sr, "chunks": cap.chunks.count,
                    "peak": peak, "clipped": clipped, "chunkGaps": underruns.count, "underruns": a.starvations, "pausesMs": a.silenceSeconds.map { $0 * 1000 }, "holdPausesMs": a.pauseSeconds.map { $0 * 1000 }, "starvations": a.starvations, "sentencePauses": a.sentencePauses, "worstPauseMs": a.worstPauseSeconds * 1000,
                    "text": text, "segments": pipeline.segmentsBegun, "reply": pipeline.conversationHistory.last(where: { $0.role == .assistant })?.text ?? "",
                    "firstAudioMs": ((cap.chunks.first?.t ?? t0) - t0) * 1000, "rateBusy": pipeline.ttsManager.rateBusy, "rateIdle": pipeline.ttsManager.rateIdle,
                    "maxGapMs": (gaps.max() ?? 0) * 1000, "gapsMs": gaps.map { max(0, $0) * 1000 }, "sumGapS": underruns.reduce(0, +), "sr": sr] as [String: Any]
        }
        h.registerState("stt") {
            ["error": pipeline.sttManager.error ?? "", "listening": pipeline.sttManager.isListening, "aecActive": pipeline.sharedAudio.aecActive]
        }
        h.registerState("tts") {
            let tts = pipeline.ttsManager
            return ["error": tts.error ?? "", "isSpeaking": tts.isSpeaking, "failureCount": tts.failureCount,
                    "suppressedCount": tts.suppressedCount, "inactive": tts.isInactive,
                    "resignCount": tts.resignCount, "model": tts.modelKind,
                    "scenes": UIApplication.shared.connectedScenes.map { "\($0.activationState.rawValue)" },
                    "appState": ["active", "inactive", "background"][UIApplication.shared.applicationState.rawValue]] as [String: Any]
        }
        h.register("toggle_listening") { _ in
            pipeline.toggleListening()
            return String(describing: pipeline.state)
        }
        // R01: waits (in-app, 10 ms polls) until the remote reply in flight has `tokens` content deltas, then
        // resets the chat (barge-in path: cancels the HTTP request). Reports whether it was streaming at that moment.
        // `text` injects the user turn inside this command: a separate inject_transcript command reaches the app
        // through the devicectl inbox seconds before this one, which is longer than a short remote reply takes to finish.
        h.register("remote_cancel_after") { args in
            let n = (args["tokens"] as? Int) ?? 3
            let timeout = (args["timeout"] as? Double) ?? 30
            if let text = args["text"] as? String {
                guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
                pipeline.debugInjectUtterance(text)
            }
            let start = Date()
            while Date().timeIntervalSince(start) < timeout {
                if let r = pipeline.llmManager.remoteIfBuilt, r.isStreaming, r.liveTokens >= n { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let r = pipeline.llmManager.remoteIfBuilt
            let live = ["streaming": r?.isStreaming ?? false, "liveTokens": r?.liveTokens ?? 0] as [String: Any]
            guard live["streaming"] as? Bool == true else { throw HarnessError("no remote reply in flight: \(live)") }
            pipeline.resetChat()
            return live
        }
        h.register("reset_chat") { _ in
            harnessTurnMark = nil
            pipeline.resetChat()
            return "reset"
        }
        // Waits until the pipeline returns to listening/idle after a turn (or timeout).
        h.register("wait_turn") { args in
            let timeout = (args["timeout"] as? Double) ?? 60
            let start = Date()
            try await Task.sleep(for: .milliseconds(300))
            while Date().timeIntervalSince(start) < timeout {
                // After an inject, the turn is done only when a turn started after it has ended: the state is still `listening`
                // while the injected words are being recognised, and the last entry is then the user's own question. The reply
                // is the last entry only if that turn added it; a turn that ended without a reply returns "".
                if pipeline.state == .listening || pipeline.state == .idle {
                    guard let m = harnessTurnMark else { return pipeline.conversationHistory.last?.text ?? "" }
                    if pipeline.debugTurnsBegun > m.turns {
                        harnessTurnMark = nil
                        let last = pipeline.conversationHistory.last
                        return last?.role == .assistant && last?.id != m.lastID ? (last?.text ?? "") : ""
                    }
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw HarnessError("timeout waiting for turn; state=\(pipeline.state)")
        }
    }

    /// Waits for the engine to come back, then measures input-tap recovery over 1 s.
    static func recoveryReport(pipeline: VoicePipeline, restarts0: Int, stateBefore: String, stateDuring: String) async throws -> [String: Any] {
        let a = pipeline.sharedAudio
        var waited = 0
        while !a.engineIsRunning, waited < 40 { try await Task.sleep(for: .milliseconds(100)); waited += 1 }
        try await Task.sleep(for: .milliseconds(700))   // let any stray second restart show up
        let taps0 = a.bridge.inputTapCount
        try await Task.sleep(for: .milliseconds(1000))
        let tps = Double(a.bridge.inputTapCount - taps0)
        let capture = a.isInputCaptureActive
        return ["restarts": a.restartCount - restarts0, "engineRunning": a.engineIsRunning,
                "stateBefore": stateBefore, "stateDuring": stateDuring, "stateAfter": String(describing: pipeline.state),
                "inputCaptureActive": capture, "tapsPerSecond": tps,
                "tapRateRecovered": capture ? tps > 0 : NSNull(), "aecActive": a.aecActive,
                "tapInstalled": a.isInputTapInstalled,
                "drops": a.bridge.drops, "streamDrops": a.bridge.streamDrops, "lockMisses": a.bridge.lockMisses,
                "poolRebuilds": a.bridge.poolRebuilds, "poolFormat": a.bridge.poolFormat]
    }

    /// Feeds a WAV/AIFF from Documents into the live STT input at real-time pace (mic muted meanwhile).
    static func injectAudio(pipeline: VoicePipeline, rel: String, gain: Float = 1, onStart: (@Sendable () -> Void)? = nil) async throws -> [String: Any] {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let file = try AVAudioFile(forReading: docs.appendingPathComponent(rel))
        pipeline.debugEnsureSTTListening()
        try await Task.sleep(for: .milliseconds(300))
        guard pipeline.sharedAudio.bridge.inputContinuation != nil else {
            throw HarnessError("STT input stream not active")
        }
        let bridge = pipeline.sharedAudio.bridge
        bridge.micMuted = true
        defer { bridge.micMuted = false }
        let startedAt = CFAbsoluteTimeGetCurrent()
        onStart?()
        let format = file.processingFormat
        // A microphone delivers short buffers on a steady clock. 256 ms bursts, each followed by a relative sleep
        // (the recogniser sees a burst, then a gap, and the sleeps' overshoot adds up on a busy phone), are not that
        // stream: 20 ms chunks against an absolute deadline are.
        let chunk: AVAudioFrameCount = AVAudioFrameCount(format.sampleRate * 0.02)
        let clock = ContinuousClock()
        var deadline = clock.now
        var frames = 0
        while file.framePosition < file.length {
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { break }
            try file.read(into: buf, frameCount: chunk)
            if buf.frameLength == 0 { break }
            frames += Int(buf.frameLength)
            if gain != 1, let ch = buf.floatChannelData {
                for c in 0..<Int(format.channelCount) { for i in 0..<Int(buf.frameLength) { ch[c][i] *= gain } }
            }
            bridge.ingestInjected(buf)   // STT stream AND the level estimator (A02b)
            deadline += .seconds(Double(buf.frameLength) / format.sampleRate)
            try await clock.sleep(until: deadline)
        }
        let speechEndAt = CFAbsoluteTimeGetCurrent()   // the end of the user's utterance (plan 4.6): the last speech frame has played in
        // Trailing silence so end-of-utterance fires.
        if let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) {
            silence.frameLength = chunk
            for ch in 0..<Int(format.channelCount) {
                silence.floatChannelData?[ch].update(repeating: 0, count: Int(chunk))
            }
            for _ in 0..<Int(1.5 * format.sampleRate / Double(chunk)) {
                bridge.ingestInjected(silence)
                deadline += .seconds(Double(chunk) / format.sampleRate)
                try await clock.sleep(until: deadline)
            }
        }
        return ["frames": frames, "sampleRate": format.sampleRate, "startedAt": startedAt, "speechEndAt": speechEndAt, "endedAt": CFAbsoluteTimeGetCurrent()]
    }
}
#endif
