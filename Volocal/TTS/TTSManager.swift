import Foundation
import AVFoundation
import FluidAudio
import os
import UIKit

private let logger = VLog.logger("tts")

/// Wraps FluidAudio's PocketTtsManager for on-device streaming text-to-speech.
/// Uses SharedAudioEngine for audio output instead of creating its own AVAudioEngine.
@MainActor
final class TTSManager: ObservableObject, SegmentSpeaker {
    @Published var isSpeaking: Bool = false
    @Published var selectedVoice: String = "alba"
    @Published var error: String?

    /// Speech speed (AU02): 0.75...1.5 time-stretch, pitch preserved. Applied to the shared engine's time-pitch node.
    var speed: Double = 1.0 {
        didSet {
            let c = SharedAudioEngine.clampRate(speed)
            if c != speed { speed = c; return }
            sharedAudio?.playbackRate = c
        }
    }
    /// Result of the last `speak` (harness `speak_test`).
    struct SpokenStats {
        var spokeMs = 0.0, audioMs = 0.0, sourceAudibleMs = 0.0, speed = 1.0, chunks = 0
        var outputUpdates = 0, outputHz = 0.0, completedAtMs = 0.0
    }
    private(set) var lastSpoken = SpokenStats()
    /// Last text handed to PocketTTS (harness state).
    private(set) var lastNormalized = ""
    private var engine: PocketTtsManager?
    /// Which FlowLM path the engine loaded: `stateful`, `legacy`, or empty before the engine is up (harness state).
    private(set) var modelKind = ""
    private var speakTask: Task<Void, Never>?
    private var hasTrackedFirstInference = false
    var metrics: SystemMetrics?

    /// Whether the LLM is decoding right now (synthesis is slower then; the two rates are tracked apart).
    var isLLMBusy: () -> Bool = { false }
    /// Measured synthesis speed (audio seconds per wall second, running average) with the LLM decoding and idle,
    /// and measured speech length per character. Start values are deliberately pessimistic.
    private(set) var rateBusy = 0.8, rateIdle = 1.0, secondsPerChar = 0.065
    private static let rateMargin = 0.85

    /// Diagnostics (harness): real failures vs. failures swallowed because the app was inactive.
    private(set) var failureCount = 0
    private(set) var suppressedCount = 0
    private(set) var resignCount = 0
    /// True between willResignActive and didBecomeActive. PocketTTS runs on CoreML (GPU/ANE), which the OS
    /// refuses to a non-foreground app, so no synthesis may run (or report errors) while inactive.
    private(set) var isInactive = false
    private var observers: [NSObjectProtocol] = []
    /// Called when backgrounding cut a speech short, so the pipeline drops the rest of the turn.
    var onInterrupted: (() -> Void)?

    /// Shared audio engine — injected by VoicePipeline
    weak var sharedAudio: SharedAudioEngine?

    static let voiceNames = [
        "alba", "marius", "javert", "jean",
        "fantine", "cosette", "eponine", "azelma"
    ]

    init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willResignActive() }
        })
        // The OS suspends the app (and refuses GPU/ANE) once it is in the background, even when the scene never
        // reached `active` first (a system overlay was up), so entering the background blocks TTS too.
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didEnterBackground() }
        })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didBecomeActive() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didBecomeActive() }
        })
    }

    /// Backgrounding: cancel in-flight synthesis and drop queued audio before the OS suspends us, so no
    /// CoreML call is left running against a revoked GPU/ANE.
    func didEnterBackground() {
        // Perception mode is always on: the audio background mode keeps the app running and the companion keeps talking with the screen off.
        guard !PerceptionSenses.isPerception else { return }
        guard !isInactive else { return }
        logger.info("[tts] enter_background")
        willResignActive()
    }

    func willResignActive() {
        guard !PerceptionSenses.isPerception else { return }
        isInactive = true
        resignCount += 1
        let wasSpeaking = isSpeaking
        stop()
        logger.info("[tts] resign_active wasSpeaking=\(wasSpeaking)")
        if wasSpeaking { onInterrupted?() }
    }

    func didBecomeActive() {
        isInactive = false
        logger.info("[tts] become_active")
    }

    /// Initialize the TTS engine from the persistent local models (X01: never downloads; a missing file is an
    /// error naming it), then runs a dummy generation to warm up.
    func initialize() async {
        ModelRegistry.migrateLegacyTTS()
        let base = ModelRegistry.ttsBaseDirectory
        let missing = ModelRegistry.missingTTSFiles(repo: ModelRegistry.ttsRepoDirectory(base: base))
        guard missing.isEmpty else {
            let msg = "Text-to-speech models are missing on this device (\(missing.joined(separator: ", "))). Download them from the model screen while online."
            logger.error("[tts] init refused: \(msg)")
            self.error = msg
            return
        }
        do {
            let manager = PocketTtsManager(directory: base)
            try await manager.initialize()
            self.engine = manager
            self.modelKind = await manager.modelKind()
            fetchStatefulModelInBackground()

            // The persisted voice is used only if its file is on disk; otherwise the default cached voice (S05).
            let effective = VoiceLibrary.effective(persisted: selectedVoice, onDisk: VoiceLibrary.onDisk())
            if effective != selectedVoice {
                logger.info("[tts] voice fallback persisted=\(selectedVoice) using=\(effective) (not on disk)")
                selectedVoice = effective
            }
            // Warm up: force CoreML to compile models, with the voice that will be used.
            logger.info("TTS warmup: running dummy generation...")
            try await ensureLoaded(effective)
            logger.info("TTS warmup done")
        } catch {
            self.error = "TTS init failed: \(error.localizedDescription)"
        }
    }

    /// The stateful FlowLM is fetched in the background on an install that has the legacy models only (iOS 18+,
    /// online, not on cellular). Never blocks boot or speech, never required; the next TTS load picks it up.
    private func fetchStatefulModelInBackground() {
        let repo = ModelRegistry.ttsRepoDirectory(base: ModelRegistry.ttsBaseDirectory)
        guard ModelRegistry.statefulTTSWanted(repo: repo), !NetworkGate.shared.isExpensive,
              (try? NetworkGate.allow(.download)) != nil else { return }
        Task.detached(priority: .background) {
            do {
                try await PocketTtsStatefulDownloader.ensure(repoDirectory: repo)
                logger.info("[tts] stateful model downloaded: used from the next TTS load")
            } catch {
                logger.info("[tts] stateful model download failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Voices (S05)

    /// Voices whose conditioning file has been loaded into the engine this session.
    private var loadedVoices: Set<String> = []

    /// Loads a voice's conditioning data into the engine (one warm-up frame), logging
    /// `[tts] voice=<name> loaded ms=<n>`. Never downloads: the file must already be on disk.
    func ensureLoaded(_ voice: String) async throws {
        guard let engine else { throw TTSError.engineNotLoaded }
        guard VoiceLibrary.isKnown(voice) else { throw TTSError.unknownVoice(voice) }
        guard VoiceLibrary.isOnDisk(voice) else { throw TTSError.voiceNotOnDisk(voice) }
        if loadedVoices.contains(voice) { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        let stream = try await engine.synthesizeStreaming(text: "Hi", voice: voice)
        for try await _ in stream { break }   // one frame is enough
        loadedVoices.insert(voice)
        let kind = await engine.modelKind()
        logger.info("[tts] voice=\(voice) loaded ms=\(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) cu=\(UserDefaults.standard.string(forKey: "tts.cu") ?? "cpu") model=\(kind)")
    }

    /// Downloads one voice file (explicit request only). Unknown names are rejected before any network use.
    func downloadVoice(_ voice: String) async throws {
        guard VoiceLibrary.isKnown(voice) else {
            logger.info("[tts] unknown voice rejected name=\(voice)")
            throw TTSError.unknownVoice(voice)
        }
        guard let repo = VoiceLibrary.repoDirectory() else { throw TTSError.engineNotLoaded }
        if VoiceLibrary.isOnDisk(voice, repo: repo) { return }
        try NetworkGate.allow(.download)   // X01: offline refuses before any request
        let t0 = CFAbsoluteTimeGetCurrent()
        logger.info("[tts] voice=\(voice) download start")
        _ = try await PocketTtsResourceDownloader.ensureVoice(voice, repoDirectory: repo)
        let kb = ((try? FileManager.default.attributesOfItem(atPath: VoiceLibrary.fileURL(voice, repo: repo).path)[.size] as? Int) ?? 0) / 1024
        logger.info("[tts] voice=\(voice) downloaded kb=\(kb) ms=\(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))")
    }

    /// Makes `voice` the live voice. Unknown -> `unknownVoice` (no network); not on disk -> downloads only when
    /// `download` is true, else `voiceNotOnDisk`. Returns after the voice is loaded.
    func selectVoice(_ voice: String, download: Bool = false) async throws {
        guard VoiceLibrary.isKnown(voice) else {
            logger.info("[tts] unknown voice rejected name=\(voice)")
            throw TTSError.unknownVoice(voice)
        }
        if !VoiceLibrary.isOnDisk(voice) {
            guard download else { throw TTSError.voiceNotOnDisk(voice) }
            try await downloadVoice(voice)
        }
        stop()
        try await ensureLoaded(voice)
        selectedVoice = voice
    }

    /// Removes a voice file (DEBUG harness, to prove download/fallback). `alba` ships with the models and is kept.
    func removeVoiceFile(_ voice: String) throws {
        guard VoiceLibrary.isKnown(voice), voice != VoiceLibrary.defaultVoice, let repo = VoiceLibrary.repoDirectory() else {
            throw TTSError.unknownVoice(voice)
        }
        try? FileManager.default.removeItem(at: VoiceLibrary.fileURL(voice, repo: repo))
        loadedVoices.remove(voice)
    }

    var playbackEpoch: Int { sharedAudio?.playbackEpoch ?? 0 }

    /// Synthesize text via streaming and play frames through shared audio engine.
    /// `epoch` (R3-12): frames are not scheduled once the playback epoch moved on (a restart stopped playback).
    /// `hooks.onBegan` fires in the same MainActor turn as the first scheduled buffer; `hooks.onAudible` when that
    /// audio starts to sound (M03). `voice` overrides the selected voice for this call (Preview).
    @discardableResult
    func speak(_ text: String, waitForPlayback: Bool, epoch: Int?, hooks: SegmentHooks) async -> SpokenStats {
        await speak(text, waitForPlayback: waitForPlayback, epoch: epoch, hooks: hooks, voice: nil)
    }

    @discardableResult
    func speak(_ rawText: String, waitForPlayback: Bool = true, epoch: Int? = nil, hooks: SegmentHooks = SegmentHooks(), voice voiceOverride: String? = nil) async -> SpokenStats {
        while let r = renderTask { r.cancel(); _ = await r.value }   // hand the engine over: the render ends (at its next step) before this call starts
        // PocketTTS gets simplified text (curly quotes, dashes, emoji, markdown); the transcript keeps the original.
        let text = TTSText.normalize(rawText)
        #if DEBUG
        logger.info("[tts.in] raw=\"\(rawText)\" normalized=\"\(text)\"")
        #else
        logger.info("[tts.in] rawChars=\(rawText.count) normalizedChars=\(text.count)")
        #endif
        guard !text.isEmpty else {
            logger.info("[tts.in] skipped (empty after normalization)")
            return SpokenStats()
        }
        lastNormalized = text
        // Never hand the engine a voice that is not on disk (it would download it): fall back to the default.
        let wanted = voiceOverride ?? selectedVoice
        let voice = VoiceLibrary.isOnDisk(wanted) ? wanted : VoiceLibrary.effective(persisted: wanted, onDisk: VoiceLibrary.onDisk())

        guard !isInactive else {
            suppressedCount += 1
            logger.info("[tts.in] skipped (app inactive)")
            return SpokenStats()
        }
        speakTask?.cancel()

        isSpeaking = true
        error = nil

        let speakTimeout: TimeInterval = 30
        var stats = SpokenStats()
        let task = Task(priority: .userInitiated) {
            do {
                guard let engine = engine else {
                    throw TTSError.engineNotLoaded
                }
                guard let sharedAudio else {
                    throw TTSError.noSharedAudio
                }

                logger.info("speak start: \"\(text)\"")
                sharedAudio.playbackRate = speed
                stats.speed = sharedAudio.playbackRate
                var firstScheduled: CFAbsoluteTime = 0
                var audioSamples = 0
                var source = AudibleSpanTracker(sampleRate: sharedAudio.ttsFormat.sampleRate)
                var updates0 = 0

                if !hasTrackedFirstInference {
                    metrics?.beginTracking("TTS (PocketTTS)")
                }

                let genStart = CFAbsoluteTimeGetCurrent()
                var chunkCount = 0

                // Playback of a dry player starts only once the queued lead covers how far synthesis is expected
                // to fall behind over the rest of the sentence (see `SharedAudioEngine.requiredLead`).
                let busy = isLLMBusy()
                let expected = Double(text.count) * secondsPerChar
                reportOutlook(produced: 0, expected: expected, busy: busy, since: genStart)
                sharedAudio.setGenerationActive(true)
                isSynthesizing = true
                defer { sharedAudio.setGenerationActive(false); isSynthesizing = false }
                // A voice file that is not on disk is downloaded on demand by FluidAudio: that is network use and
                // goes through the gate (offline it throws before any request).
                if !ModelRegistry.ttsVoiceOnDisk(voice) { try NetworkGate.allow(.download) }
                // One `[tts.stage]` line per synthesis call: where its time went (the stages overlap, see StageTimings).
                let chars = text.count
                let stream = try await engine.synthesizeStreaming(
                    text: text,
                    voice: voice,
                    temperature: 0.4,
                    onTimings: { t in
                        let f = { (v: Double) in String(format: "%.0f", v) }
                        logger.info("[tts.stage] chars=\(chars) frames=\(t.frames) prefill_ms=\(f(t.prefillMs)) flowlm_ms=\(f(t.flowlmMs)) flowdec_ms=\(f(t.flowDecMs)) mimi_ms=\(f(t.mimiMs)) wall_ms=\(f(t.wallMs)) llmBusy=\(busy)")
                    }
                )
                let setupMs = (CFAbsoluteTimeGetCurrent() - genStart) * 1000
                logger.info("[tts.stage] setup_ms=\(String(format: "%.0f", setupMs))")

                for try await frame in stream {
                    if !hasTrackedFirstInference {
                        hasTrackedFirstInference = true
                        metrics?.endTracking("TTS (PocketTTS)")
                    }
                    if Task.isCancelled { break }
                    if let epoch, sharedAudio.playbackEpoch != epoch {
                        logger.info("[tts] stale epoch=\(epoch) now=\(sharedAudio.playbackEpoch): frame not scheduled")
                        break
                    }

                    if CFAbsoluteTimeGetCurrent() - genStart > speakTimeout {
                        logger.warning("speak timeout after \(speakTimeout)s, aborting")
                        break
                    }

                    chunkCount += 1
                    stats.chunks = chunkCount
                    logger.debug("chunk \(chunkCount): \(frame.samples.count) samples")
                    var first = false
                    var lead = 0.0, wasPlaying = false
                    if firstScheduled == 0 {
                        first = true
                        firstScheduled = CFAbsoluteTimeGetCurrent()
                        updates0 = sharedAudio.bridge.levels.snapshot.outputUpdates
                        sharedAudio.bridge.levels.beginAudibleSpan()
                        lead = sharedAudio.leadSeconds; wasPlaying = sharedAudio.isPlayerRunning
                    }
                    audioSamples += frame.samples.count
                    source.feed(frame.samples)
                    reportOutlook(produced: Double(audioSamples) / sharedAudio.ttsFormat.sampleRate, expected: expected, busy: busy, since: genStart)
                    sharedAudio.scheduleTTSBuffer(frame.samples)
                    if first {
                        hooks.onBegan()
                        watchAudible(hooks.onAudible, lead: lead, wasPlaying: wasPlaying, scheduledAt: firstScheduled)
                    }
                }
                let produced = Double(audioSamples) / sharedAudio.ttsFormat.sampleRate
                if !Task.isCancelled, produced >= 1 {
                    let rate = produced / max(CFAbsoluteTimeGetCurrent() - genStart, 0.001)
                    if busy { rateBusy = (rateBusy + rate) / 2 } else { rateIdle = (rateIdle + rate) / 2 }
                    secondsPerChar = (secondsPerChar + produced / Double(text.count)) / 2
                    logger.info("[tts.rt] audioS=\(String(format: "%.2f", produced)) rate=\(String(format: "%.2f", rate)) llmBusy=\(busy)")
                }

                logger.info("speak generation done: \(chunkCount) chunks")
                stats.chunks = chunkCount

                if waitForPlayback && !Task.isCancelled && chunkCount > 0 {
                    await sharedAudio.waitForPlaybackCompletion()
                    let end = CFAbsoluteTimeGetCurrent()
                    let wall = end - firstScheduled
                    stats.chunks = chunkCount
                    // Audible duration (first to last audible output window at the mixer tap): excludes start latency, includes the time-stretch.
                    stats.spokeMs = sharedAudio.bridge.levels.audibleSpanMs
                    stats.sourceAudibleMs = source.spanMs
                    stats.audioMs = Double(audioSamples) / sharedAudio.ttsFormat.sampleRate * 1000
                    stats.outputUpdates = sharedAudio.bridge.levels.snapshot.outputUpdates - updates0
                    stats.outputHz = wall > 0 ? Double(stats.outputUpdates) / wall : 0
                    stats.completedAtMs = FileLogSink.monotonicMs()
                    logger.info("[tts] spoke ms=\(Int(stats.spokeMs)) audioMs=\(Int(stats.audioMs)) sourceAudibleMs=\(Int(stats.sourceAudibleMs)) speed=\(String(format: "%.2f", stats.speed)) chunks=\(chunkCount)")
                    logger.info("[audio.out] rate≈\(Int(stats.outputHz.rounded()))Hz updates=\(stats.outputUpdates)")
                    logger.info("[tts] done")
                }
            } catch {
                if Task.isCancelled || isInactive {
                    // Cancelled by stop()/backgrounding: an expected abort, not a TTS failure.
                    suppressedCount += 1
                    logger.info("[tts] speak aborted (inactive=\(isInactive)): \(error.localizedDescription)")
                } else {
                    failureCount += 1
                    logger.error("speak failed: \(error.localizedDescription)")
                    self.error = "TTS failed: \(error.localizedDescription)"
                }
            }
            if !Task.isCancelled && waitForPlayback {
                self.isSpeaking = false
            }
            logger.info("speak end")
        }
        // Set speakTask BEFORE await to avoid race condition (bug #2.10)
        speakTask = task
        await task.value
        lastSpoken = stats
        return stats
    }

    // MARK: Cached acknowledgements (turn flow)

    /// The voice a speech call would use now: the selected one, or the default when its file is not on disk.
    var effectiveVoice: String {
        VoiceLibrary.isOnDisk(selectedVoice) ? selectedVoice : VoiceLibrary.effective(persisted: selectedVoice, onDisk: VoiceLibrary.onDisk())
    }
    /// The engine is loaded and speech can be made.
    var canRender: Bool { engine != nil && !isInactive && error == nil }

    /// Synthesises `rawText` to samples without playing it (a cached acknowledgement is made once per voice setting). Nil when it could not be made
    /// or the task was cancelled; nothing is scheduled on the player and `isSynthesizing` stays false.
    func render(_ rawText: String, voice: String) async -> [Float]? {
        let text = TTSText.normalize(rawText)
        guard !text.isEmpty, let engine, !isInactive, !isSynthesizing, !isSpeaking, renderTask == nil else { return nil }
        let task = Task { @MainActor [weak self] () -> [Float]? in
            do {
                try await self?.ensureLoaded(voice)
                let stream = try await engine.synthesizeStreaming(text: text, voice: voice, temperature: 0.4)
                var out: [Float] = []
                for try await frame in stream {
                    if Task.isCancelled { return nil }
                    out.append(contentsOf: frame.samples)
                }
                return Task.isCancelled || out.isEmpty ? nil : out
            } catch {
                logger.info("[tts] render failed: \(error.localizedDescription)")
                return nil
            }
        }
        renderTask = task
        // A cancelled caller (a turn began) ends the render too.
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        renderTask = nil
        return result
    }
    /// The acknowledgement render in flight: a speech call ends it first, so speech always has the engine.
    private var renderTask: Task<[Float]?, Never>?

    /// Plays rendered samples behind whatever is queued on the player. Returns once they are scheduled (the next sentence is synthesised while they play).
    @discardableResult
    func playRendered(_ samples: [Float], epoch: Int?, hooks: SegmentHooks, onPlayedBack: (@MainActor () -> Void)?) async -> SpokenStats {
        var stats = SpokenStats()
        guard !samples.isEmpty, let sharedAudio, !isInactive else { return stats }
        if let epoch, sharedAudio.playbackEpoch != epoch { return stats }
        isSpeaking = true
        sharedAudio.playbackRate = speed
        stats.speed = sharedAudio.playbackRate
        sharedAudio.bridge.levels.beginAudibleSpan()
        let lead = sharedAudio.leadSeconds, wasPlaying = sharedAudio.isPlayerRunning
        let scheduledAt = CFAbsoluteTimeGetCurrent()
        sharedAudio.scheduleTTSBuffer(samples, onPlayedBack: onPlayedBack)
        stats.chunks = 1
        stats.audioMs = Double(samples.count) / sharedAudio.ttsFormat.sampleRate * 1000
        hooks.onBegan()
        watchAudible(hooks.onAudible, lead: lead, wasPlaying: wasPlaying, scheduledAt: scheduledAt)
        return stats
    }

    private func reportOutlook(produced: Double, expected: Double, busy: Bool, since genStart: CFAbsoluteTime) {
        guard let sharedAudio else { return }
        var rate = busy ? rateBusy : rateIdle
        let wall = CFAbsoluteTimeGetCurrent() - genStart
        if produced >= 1, wall > 0 { rate = min(rate, produced / wall) }
        sharedAudio.setSynthesisOutlook(remaining: max(expected - produced, 1),
                                        rate: rate * Self.rateMargin / max(sharedAudio.playbackRate, 0.1))
    }

    static let outputSpinUpTimeout: CFTimeInterval = 1.5

    /// Calls `onAudible` when audio scheduled at `scheduledAt` starts to sound: the player must be running and the
    /// `lead` seconds already queued before it must have played. Dropped when playback is stopped meanwhile.
    func watchAudible(_ onAudible: @escaping @MainActor () -> Void, lead: Double, wasPlaying: Bool, scheduledAt: CFAbsoluteTime) {
        guard let a = sharedAudio else { return }
        let epoch = a.playbackEpoch
        Task { @MainActor [weak a] in
            var start = scheduledAt
            if !wasPlaying || !(a?.isPlayerRunning ?? false) {
                while let a, !a.isPlayerRunning, a.playbackEpoch == epoch, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
                // A player started from a stop needs the output path to spin up (~300 ms on device): `isPlaying` is true
                // long before sound reaches the speaker. Wait until the output tap hears this segment's audio.
                let giveUp = CFAbsoluteTimeGetCurrent() + Self.outputSpinUpTimeout
                while let a, a.isOutputTapInstalled, !a.bridge.levels.audibleSpanStarted, a.playbackEpoch == epoch,
                      !Task.isCancelled, CFAbsoluteTimeGetCurrent() < giveUp { try? await Task.sleep(for: .milliseconds(10)) }
                start = CFAbsoluteTimeGetCurrent()
            }
            let due = start + lead
            while CFAbsoluteTimeGetCurrent() < due, a?.playbackEpoch == epoch, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(min(20, max(1, Int((due - CFAbsoluteTimeGetCurrent()) * 1000)))))
            }
            guard let a, a.playbackEpoch == epoch, !Task.isCancelled else { return }
            onAudible()
        }
    }

    /// Waits until everything already scheduled has played, then clears `isSpeaking`. Pairs with
    /// `speak(_, waitForPlayback: false)`, which returns once synthesis is done so the next sentence can be
    /// synthesized while this one is still playing (no silent gap per sentence, a lead that absorbs slow synthesis).
    func finishPlayback(until interrupt: (@MainActor () -> Bool)?) async -> Bool {
        let done = await sharedAudio?.waitForPlaybackCompletion(interrupt: interrupt) ?? true
        if done, !Task.isCancelled { isSpeaking = false }
        return done
    }

    /// True while a sentence is being synthesized (frames still being produced).
    private(set) var isSynthesizing = false
    /// Seconds of audio queued ahead of the playhead.
    var queuedLeadSeconds: Double { sharedAudio?.leadSeconds ?? 0 }

    /// Stop all audio playback and cancel in-flight generation.
    func stop() {
        speakTask?.cancel()
        speakTask = nil
        sharedAudio?.stopPlayback()
        isSpeaking = false
    }
}

enum TTSError: LocalizedError {
    case engineNotLoaded
    case noSharedAudio
    case unknownVoice(String)
    case voiceNotOnDisk(String)

    var errorDescription: String? {
        switch self {
        case .engineNotLoaded:
            return "TTS engine not loaded. Call initialize() first."
        case .noSharedAudio:
            return "No shared audio engine available."
        case .unknownVoice(let v):
            return "Unknown voice '\(v)'. Voices: \(TTSManager.voiceNames.joined(separator: ", "))"
        case .voiceNotOnDisk(let v):
            return "Voice '\(v)' is not downloaded."
        }
    }
}
