import Foundation
import AVFoundation
import FluidAudio
import os
import UIKit

private let logger = VLog.logger("tts")

/// Wraps FluidAudio's PocketTtsManager for on-device streaming text-to-speech.
/// Uses SharedAudioEngine for audio output instead of creating its own AVAudioEngine.
@MainActor
final class TTSManager: ObservableObject {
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
    private var speakTask: Task<Void, Never>?
    private var hasTrackedFirstInference = false
    var metrics: SystemMetrics?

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
        guard !isInactive else { return }
        logger.info("[tts] enter_background")
        willResignActive()
    }

    func willResignActive() {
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

    /// Initialize the TTS engine. Downloads CoreML models on first use,
    /// then runs a dummy generation to warm up.
    func initialize() async {
        do {
            let manager = PocketTtsManager()
            try await manager.initialize()
            self.engine = manager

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
        logger.info("[tts] voice=\(voice) loaded ms=\(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))")
    }

    /// Downloads one voice file (explicit request only). Unknown names are rejected before any network use.
    func downloadVoice(_ voice: String) async throws {
        guard VoiceLibrary.isKnown(voice) else {
            logger.info("[tts] unknown voice rejected name=\(voice)")
            throw TTSError.unknownVoice(voice)
        }
        guard let repo = VoiceLibrary.repoDirectory() else { throw TTSError.engineNotLoaded }
        if VoiceLibrary.isOnDisk(voice, repo: repo) { return }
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

    /// Synthesize text via streaming and play frames through shared audio engine.
    /// `voice` overrides the selected voice for this call (Preview).
    @discardableResult
    func speak(_ rawText: String, waitForPlayback: Bool = true, voice voiceOverride: String? = nil) async -> SpokenStats {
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
        let task = Task {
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

                sharedAudio.setGenerationActive(true)
                defer { sharedAudio.setGenerationActive(false) }
                let stream = try await engine.synthesizeStreaming(
                    text: text,
                    voice: voice,
                    temperature: 0.4
                )

                for try await frame in stream {
                    if !hasTrackedFirstInference {
                        hasTrackedFirstInference = true
                        metrics?.endTracking("TTS (PocketTTS)")
                    }
                    if Task.isCancelled { break }

                    if CFAbsoluteTimeGetCurrent() - genStart > speakTimeout {
                        logger.warning("speak timeout after \(speakTimeout)s, aborting")
                        break
                    }

                    chunkCount += 1
                    logger.debug("chunk \(chunkCount): \(frame.samples.count) samples")
                    if firstScheduled == 0 {
                        firstScheduled = CFAbsoluteTimeGetCurrent()
                        updates0 = sharedAudio.bridge.levels.snapshot.outputUpdates
                        sharedAudio.bridge.levels.beginAudibleSpan()
                    }
                    audioSamples += frame.samples.count
                    source.feed(frame.samples)
                    sharedAudio.scheduleTTSBuffer(frame.samples)
                }

                logger.info("speak generation done: \(chunkCount) chunks")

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

    /// Waits until everything already scheduled has played, then clears `isSpeaking`. Pairs with
    /// `speak(_, waitForPlayback: false)`, which returns once synthesis is done so the next sentence can be
    /// synthesized while this one is still playing (no silent gap per sentence, a lead that absorbs slow synthesis).
    func finishPlayback() async {
        await sharedAudio?.waitForPlaybackCompletion()
        if !Task.isCancelled { isSpeaking = false }
    }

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
