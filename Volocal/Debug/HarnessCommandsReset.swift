#if DEBUG
import Foundation

private let logger = VLog.logger("harness")

/// `phone_reset`: puts the app back to what a fresh install with the default model has, so a run never measures what the run before it left
/// behind (settings, a seeded window, saved notes, debug toggles). `scripts/device-lock.sh` runs it when the lock is taken and when it is given back.
/// Kept: the downloaded model files and the selected model, the installed knowledge packs, the dev models, the Brave key (and the remote API key).
@MainActor
enum HarnessCommandsReset {
    static func install(pipeline: VoicePipeline) {
        // phone_reset {}: the state after the reset (memory rows, timeline turns, persona, llm mode, camera mode, autoRecall, maxTokens) and `dirty`, what could not be reset.
        Harness.shared.register("phone_reset") { _ in
            await reset(pipeline: pipeline)
        }
    }

    /// The reset, in the order that leaves nothing behind: the chat and the rules and persona first, then Erase memory (it writes the
    /// topic phrases of the rules back, so the rules must be gone by then), then the settings, then the runtime knobs the harness commands set.
    static func reset(pipeline: VoicePipeline, settings: SettingsStore = .shared, recorder rec: TimelineRecorder = .shared,
                      personas: PersonaStore = .shared, rules: RuleStore = .shared) async -> [String: Any] {
        var dirty: [String] = []
        func attempt(_ what: String, _ body: () async throws -> Void) async {
            do { try await body() } catch { dirty.append("\(what): \(error)"); logger.error("[reset] \(what) failed: \(error)") }
        }
        let llm = pipeline.llmManager.local

        // reset_chat: stops a turn or speech and empties the live window.
        HarnessCommands.harnessTurnMark = nil
        pipeline.resetChat()
        // rules_state {op: clear}, persona_reset.
        await attempt("rules") { for r in rules.rules { try rules.delete(id: r.id) } }
        await attempt("personas") {
            for p in personas.personas where !p.isBuiltIn { try await personas.delete(id: p.id) }
            for p in personas.personas where p.isBuiltIn { _ = try await personas.resetBuiltIn(id: p.id) }
            _ = try await personas.select(id: Persona.defaultID)
            while personas.applyPending { try await Task.sleep(for: .milliseconds(100)) }
        }
        // timeline_erase: what Settings > Memory > Erase memory does (turns, notes, summaries, facts, vectors, the index).
        await rec.erase()
        // Perception mode's store: readings, the overheard log, the glance, the acts and the agenda.
        PerceptionStore.shared.reset()
        pipeline.perceptionJob.reset()
        PerceptionSenses.forgetLearned()   // the places and the home Wi-Fi it learned
        rec.debugSavingOff = false   // timeline_saving {on: true}

        // Every setting, in one call (the keys are listed at `SettingsStore.resetToDefaults`).
        settings.resetToDefaults()
        // What the settings drive in the live objects (the pipeline reads them at load, so a reset has to put them there).
        llm.thinking = settings.llm.thinking
        pipeline.ttsManager.speed = settings.voice.speed
        settings.speedObserver?(settings.voice.speed)
        settings.eouObserver?(settings.voice.eouDebounceMs)
        settings.companionEffectObserver?(settings.voice.companionEffect)
        settings.breathingObserver?(settings.voice.breathing)
        if pipeline.ttsManager.selectedVoice != settings.voice.voiceName {
            await attempt("voice") { try await VoiceController.shared.select(settings.voice.voiceName, download: false) }
        }

        // LLM runtime knobs: llm_config (maxTokens, greedy), set_sampling reset, set_context_params, set_tool_format.
        HarnessCommands.savedSampling = nil
        llm.resetSamplingToModelDefaults()
        llm.contextParams = ContextInitParams()
        llm.toolFormatOverride = ""
        // tool_decide {threshold, lead}.
        NativeToolCalling.openerThreshold = NativeToolCalling.calibratedThreshold
        PromptComposer.debugLead = nil
        // tool_debug: the debug tools off and the look gate as the pipeline installs it.
        for n in ["echo_args", "slow_echo", "par_a", "par_b"] { (pipeline.toolRegistry.tool(named: n) as? DebugTool)?.on = false }
        pipeline.lookAvailable = { [weak pipeline] in pipeline?.vision.isLookActive ?? false }

        // Debug switches of the harness.
        FaceDebugPause.shared.paused = false                // face_pause
        pipeline.sharedAudio.bridge.micIsolated = false     // mic_isolate
        pipeline.sharedAudio.debugLoudnessBypass = false    // set_voice / tts_capture {loudnessBypass}
        OfflineGuard.shared.setEnabled(false)               // set_network
        OfflineGuard.shared.reset()
        pipeline.idle.debugHeld = []                        // idle_hold
        pipeline.idle.poke()
        PowerMonitor.shared.force(nil)                      // set_low_power
        if !pipeline.sharedAudio.voiceProcessingAllowed {   // set_aec: the engine is rebuilt only when it was switched off
            pipeline.sharedAudio.voiceProcessingAllowed = true
            if !pipeline.sharedAudio.restartEngine(reason: "phone-reset-aec") { dirty.append("aec: the audio engine did not restart") }
        }
        pipeline.llmManager.router.resetRouteHistory()      // reset_route
        RouteStatus.shared.set(.ok)
        let cam = CameraService.shared                      // camera, camera_source
        cam.forceRun = false
        try? cam.useFixtureFrames([], cycleMs: 0)
        pipeline.continuousFrames.clearWindow()

        await rec.refreshStats()
        let s = rec.stats
        let sampling = llm.sampling
        return [
            "ok": dirty.isEmpty, "memoryRows": s.turns + s.notes + s.summaries + s.facts, "turns": s.turns, "notes": s.notes, "summaries": s.summaries, "facts": s.facts,
            "personaId": settings.activePersonaID, "personaName": personas.activePersona.name, "rules": rules.rules.count,
            "llmMode": settings.llm.mode.rawValue, "cameraMode": settings.camera.mode.rawValue, "cameraPosition": settings.camera.position.rawValue,
            "autoRecall": settings.memory.autoRecall, "maxTokens": sampling.maxTokens, "history": pipeline.conversationHistory.count,
            "model": settings.activeModelID,
            "toggles": ["offline": OfflineGuard.shared.enabled, "micIsolated": pipeline.sharedAudio.bridge.micIsolated, "facePaused": FaceDebugPause.shared.paused,
                        "idleHeld": pipeline.idle.debugHeld.sorted(), "savingOff": rec.debugSavingOff,
                        "toolFormatOverride": llm.toolFormatOverride, "openerThreshold": NativeToolCalling.openerThreshold, "debugLead": PromptComposer.debugLead ?? "",
                        "aec": pipeline.sharedAudio.voiceProcessingAllowed] as [String: Any],
            "calibratedOpenerThreshold": NativeToolCalling.calibratedThreshold,
            "dirty": dirty,
        ]
    }
}
#endif
