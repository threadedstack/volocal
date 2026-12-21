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
    private var speakTask: Task<Void, Never>?
    private var hasTrackedFirstInference = false
    var metrics: SystemMetrics?

    /// Whether the LLM is decoding right now (synthesis is slower then; the two rates are tracked apart).
    var isLLMBusy: () -> Bool = { false }
    /// Measured synthesis speed (audio seconds per wall second, running average) with the LLM decoding and idle,
    /// and measured speech length per character. Start values are deliberately pessimistic.
    private(set) var rateBusy = 0.8, rateIdle = 1.0, secondsPerChar = 0.065
    private static let rateMargin = 0.85
    /// Sentences queued behind the one being spoken (set by the pipeline): their synthesis time counts toward the lead
    /// a dry player waits for, so slower-than-real-time synthesis is buffered once up front, not as a pause per sentence.
    private(set) var upcomingChars = 0, upcomingSegments = 0
    /// Wall seconds from starting a sentence to its first audio chunk (running average).
    private(set) var firstChunkS = 0.8
    func noteUpcoming(chars: Int, segments: Int) { upcomingChars = chars; upcomingSegments = segments }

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

            // Warm up: force CoreML to compile models
            logger.info("TTS warmup: running dummy generation...")
            let stream = try await manager.synthesizeStreaming(text: "Hi", voice: "alba")
            for try await _ in stream {
                break // One frame is enough
            }
            logger.info("TTS warmup done")
        } catch {
            self.error = "TTS init failed: \(error.localizedDescription)"
        }
    }

    var playbackEpoch: Int { sharedAudio?.playbackEpoch ?? 0 }

    /// Synthesize text via streaming and play frames through shared audio engine.
    /// `epoch` (R3-12): frames are not scheduled once the playback epoch moved on (a restart stopped playback).
    /// `hooks.onBegan` fires in the same MainActor turn as the first scheduled buffer; `hooks.onAudible` when that
    /// audio starts to sound (M03).
    @discardableResult
    func speak(_ rawText: String, waitForPlayback: Bool = true, epoch: Int? = nil, hooks: SegmentHooks = SegmentHooks()) async -> SpokenStats {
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

                // Playback of a dry player starts only once the queued lead covers how far synthesis is expected
                // to fall behind over the rest of the sentence (see `SharedAudioEngine.requiredLead`).
                let busy = isLLMBusy()
                let expected = Double(text.count) * secondsPerChar
                reportOutlook(produced: 0, expected: expected, busy: busy, since: genStart)
                sharedAudio.setGenerationActive(true)
                defer { sharedAudio.setGenerationActive(false) }
                let stream = try await engine.synthesizeStreaming(
                    text: text,
                    voice: selectedVoice,
                    temperature: 0.4
                )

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
                        firstChunkS = (firstChunkS + min(firstScheduled - genStart, 5)) / 2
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

    private func reportOutlook(produced: Double, expected: Double, busy: Bool, since genStart: CFAbsoluteTime) {
        guard let sharedAudio else { return }
        var rate = busy ? rateBusy : rateIdle
        let wall = CFAbsoluteTimeGetCurrent() - genStart
        if produced >= 1, wall > 0 { rate = min(rate, produced / wall) }
        let outlook = Self.outlook(expected: expected, produced: produced, upcomingChars: upcomingChars,
                                   upcomingSegments: upcomingSegments, secondsPerChar: secondsPerChar, firstChunkS: firstChunkS)
        sharedAudio.setSynthesisOutlook(remaining: outlook.remaining,
                                        rate: rate * Self.rateMargin / max(sharedAudio.playbackRate, 0.1), extra: outlook.extra)
    }

    /// Audio still to synthesize (this sentence's rest plus everything queued behind it) and the first-chunk latency the
    /// queued sentences will each add.
    nonisolated static func outlook(expected: Double, produced: Double, upcomingChars: Int, upcomingSegments: Int,
                                    secondsPerChar: Double, firstChunkS: Double) -> (remaining: Double, extra: Double) {
        (max(expected - produced, 1) + Double(max(upcomingChars, 0)) * secondsPerChar, Double(max(upcomingSegments, 0)) * firstChunkS)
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

    var errorDescription: String? {
        switch self {
        case .engineNotLoaded:
            return "TTS engine not loaded. Call initialize() first."
        case .noSharedAudio:
            return "No shared audio engine available."
        }
    }
}
