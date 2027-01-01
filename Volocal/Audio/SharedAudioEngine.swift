import Foundation
import AVFoundation
import Accelerate
import os

private let logger = VLog.logger("audio")

/// Shared state between MainActor and the real-time audio thread.
/// `inputContinuation`, `isSpeaking` and the buffer pool are guarded by an unfair lock; the level fields are
/// single-word diagnostics written by the audio thread and only read by the DEBUG harness.
final class AudioBridge: @unchecked Sendable {
    private struct Guarded {
        var isSpeaking = false
        var inputContinuation: AsyncStream<PooledAudio>.Continuation?
        var pool: AudioBufferPool?
        var drops = 0            // pool empty: newest buffer dropped, never overwritten
        var streamDrops = 0      // consumer stalled: `.bufferingNewest` discarded the oldest
        var poolRebuilds = 0     // pool (re)built for a new format/size
        var unsupported = 0      // non-float / interleaved buffers we cannot pool
        var accumulator: PooledAudio?   // partially filled STT chunk (audio thread only; cleared on pool reset)
        var lastPlaybackEndAt: CFAbsoluteTime = 0  // mirror of the engine's lastSpeechEndAt for the STT thread
        var echoGain: Float?     // DEBUG harness: playback is looped back into the STT input at this gain
        var suppression: ResidualEchoSuppressor.Settings?   // nil: off (no canceller running, or the engine is down)
        var duckDrop: Float = 0   // how far the playback gain (ducking) sits under unity, on the level map (0 = not ducked)
    }
    private let guarded = OSAllocatedUnfairLock(initialState: Guarded())

    /// Input/output level meter (AU01); published per sub-block, read by the UI/harness.
    let levels = AudioLevels()

    /// Speaking gate: true while TTS is playing.
    var isSpeaking: Bool {
        get { guarded.withLock { $0.isSpeaking } }
        set { guarded.withLock { $0.isSpeaking = newValue } }
    }

    /// When playback last ended (`CFAbsoluteTime`, 0 = never); readable from the STT thread.
    var lastPlaybackEndAt: CFAbsoluteTime {
        get { guarded.withLock { $0.lastPlaybackEndAt } }
        set { guarded.withLock { $0.lastPlaybackEndAt = newValue } }
    }

    /// DEBUG harness (`self_interrupt_test`): the player tap feeds the assistant's own output back into the STT
    /// input (and the level estimator) at this gain, as an acoustic echo would. Nil = off.
    var echoGain: Float? {
        get { guarded.withLock { $0.echoGain } }
        set { guarded.withLock { $0.echoGain = newValue } }
    }

    /// The residual echo suppressor's settings (nil = off), set by the engine whenever the canceller or the gate changes.
    var echoSuppression: ResidualEchoSuppressor.Settings? {
        get { guarded.withLock { $0.suppression } }
        set { guarded.withLock { $0.suppression = newValue } }
    }
    /// The playback gain (0...1) as a level-map drop, for the suppressor's reference while the assistant is ducked.
    func setDuckDrop(forPlaybackGain g: Float) {
        let drop = g >= 1 ? 0 : -20 * log10f(max(g, 1e-3)) / (AudioLevels.ceilingDB - AudioLevels.floorDB)
        guarded.withLock { $0.duckDrop = drop }
    }
    private var suppressor = ResidualEchoSuppressor()   // audio thread only
    private var lastDuckDrop: Float = 0
    private var lastSuppression: ResidualEchoSuppressor.Settings?
    private var lastSpeaking = false
    private var lastHeld: Float = 0
    private var lastOutputNow: Float = 0

    /// The suppressor's threshold for the callback at `nowSec` (audio thread): nil when nothing is to be suppressed.
    private func suppressionThreshold(nowSec: Double) -> Float? {
        if let g = guarded.withLockIfAvailable({ ($0.suppression, $0.isSpeaking, $0.duckDrop) }) { lastSuppression = g.0; lastSpeaking = g.1; lastDuckDrop = g.2 }
        guard let settings = lastSuppression else { suppressor.reset(); return nil }   // canceller off: the mic is the mic
        if let held = levels.outputPeakIfAvailable(window: settings.holdSeconds, at: nowSec) { lastHeld = held }
        if let now = levels.outputNowIfAvailable() { lastOutputNow = now }
        return ResidualEchoSuppressor.threshold(held: lastHeld, queued: lastSpeaking, audibleNow: lastOutputNow >= 0.05, duckDrop: lastDuckDrop, settings: settings)
    }

    /// STT buffer continuation: set by STTManager on MainActor, yielded from the audio thread.
    var inputContinuation: AsyncStream<PooledAudio>.Continuation? {
        get { guarded.withLock { $0.inputContinuation } }
        set { guarded.withLock { $0.inputContinuation = newValue } }
    }

    /// Yields to the STT stream (audio thread). Holds the lock only to read the continuation.
    /// Returns false when nobody listens or the stream discarded an older buffer to make room.
    @discardableResult
    func yieldInput(_ item: PooledAudio) -> Bool {
        let c = guarded.withLock { $0.inputContinuation }
        guard let c else { return false }
        if case .dropped = c.yield(item) {
            guarded.withLock { $0.streamDrops += 1 }
            return false
        }
        return true
    }

    /// DEBUG harness: when true the mic tap drops buffers so injected audio is the only STT input.
    var micMuted: Bool = false {
        didSet { if micMuted != oldValue { clearAccumulator() } }   // never splice stale audio across a mute
    }

    /// DEBUG harness: when true the mic tap also publishes no levels, so the room cannot reach the pipeline at all
    /// (neither as words nor as a barge-in level) and injected audio is the only input.
    var micIsolated: Bool = false {
        didSet { if micIsolated != oldValue { clearAccumulator() } }
    }

    /// Last mic-tap sub-block RMS, tap callback count and last output (TTS) buffer RMS.
    /// Written from the audio thread, read by the DEBUG harness `audio_levels` recorder.
    var inputRMS: Float = 0
    var inputTapCount: Int = 0
    var outputBuffersScheduled: Int = 0

    static func rms(_ samples: UnsafePointer<Float>, count: Int) -> Float {
        AudioLevels.rms(samples, count: count)
    }

    // MARK: Pool (rebuilt on every tap install)

    /// Seconds of audio per chunk handed to STT (4080 frames at 48 kHz). The old 4096-frame tap delivered ~85 ms
    /// chunks, so the stream rode out ~680 ms of consumer stall; `STTManager.streamCapacity` now carries ~2.7 s of it.
    static let defaultSTTChunkSeconds = 0.085
    var sttChunkSeconds = AudioBridge.defaultSTTChunkSeconds

    /// Replaces the pool with a fresh one for `format`. Called on every tap (re)install: route change,
    /// Bluetooth HFP 16 kHz mono and VP toggles all go through `restartEngine`. Old leases keep their own pool.
    func resetPool(format: AVAudioFormat?, minFrames: Int = Int(AudioBufferPool.defaultFrameCapacity)) {
        let pool = format.flatMap { AudioBufferPool(format: $0, frameCapacity: AVAudioFrameCount(max(minFrames, Int(AudioBufferPool.defaultFrameCapacity)))) }
        guarded.withLock {
            $0.pool = pool
            $0.accumulator = nil
            if pool != nil { $0.poolRebuilds += 1 }
        }
        levels.reset()
    }

    var poolFormat: String { guarded.withLock { $0.pool?.formatDescription ?? "none" } }
    var poolFreeCount: Int { guarded.withLock { $0.pool?.freeCount ?? 0 } }
    var drops: Int { guarded.withLock { $0.drops } }
    var streamDrops: Int { guarded.withLock { $0.streamDrops } }
    var poolRebuilds: Int { guarded.withLock { $0.poolRebuilds } }
    var unsupportedBuffers: Int { guarded.withLock { $0.unsupported } }
    func resetCounters() { guarded.withLock { $0.drops = 0; $0.streamDrops = 0; $0.unsupported = 0 } }

    /// Drops any partially filled STT chunk (capture stopped, mic muted, pool reset).
    func clearAccumulator() { guarded.withLock { $0.accumulator = nil } }

    // MARK: Tap processing (audio thread)

    /// Counts callbacks whose STT step was skipped because a MainActor reader held the lock (audio thread only).
    private(set) var lockMisses = 0

    /// Convenience for tests / non-RT callers: wraps the buffer's `AudioBufferList`.
    func ingest(_ buffer: AVAudioPCMBuffer, sampleTime: Double? = nil, nowSec: Double = CFAbsoluteTimeGetCurrent()) {
        ingest(abl: buffer.audioBufferList, frames: Int(buffer.frameLength), sampleRate: buffer.format.sampleRate,
               sampleTime: sampleTime, nowSec: nowSec)
    }

    /// One mic callback (render thread). Allocation-free except once per ~85 ms chunk (`PooledAudio` + stream
    /// yield). Computes RMS per sub-block (before any copy), publishes levels, then appends to the accumulator
    /// under ONE try-lock acquisition: if a MainActor reader holds the lock the STT step of this 10 ms callback
    /// is skipped and counted in `lockMisses`; the audio thread never blocks on `guarded`.
    func ingest(abl: UnsafePointer<AudioBufferList>, frames: Int, sampleRate rate: Double,
                sampleTime: Double? = nil, nowSec: Double = CFAbsoluteTimeGetCurrent()) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
        levels.noteCallback(atSec: nowSec)
        inputTapCount &+= 1
        guard list.count > 0, frames > 0 else { return }
        // Non-interleaved float32 only: one AudioBuffer per channel, each with one channel.
        let channels = list.count
        let planar = list[0].mNumberChannels == 1
        if planar, let ch0 = list[0].mData?.assumingMemoryBound(to: Float.self) {
            // Isolated: the room reads as silence, except while injected audio publishes its own levels.
            if !micIsolated { publishLevels(ch0, frames: frames, rate: rate, sampleTime: sampleTime, nowSec: nowSec) }
            else if !micMuted { publishLevels(ch0, frames: frames, rate: rate, sampleTime: sampleTime, nowSec: nowSec, silent: true) }
        }
        guard !micMuted, !micIsolated else { return }
        guard planar else {
            if guarded.withLockIfAvailable({ $0.unsupported += 1 }) == nil { lockMisses &+= 1 }
            return
        }
        let chunkFrames = rate * sttChunkSeconds - 0.5

        struct Outcome { var ship: PooledAudio?; var stale: PooledAudio?; var cont: AsyncStream<PooledAudio>.Continuation? }
        let outcome: Outcome? = guarded.withLockIfAvailable { g in
            var out = Outcome()
            out.cont = g.inputContinuation
            if g.pool?.fits(sampleRate: rate, channels: channels, frames: frames) != true {
                // Different format/size than the pool was built for (rare; counted): rebuild and flush the partial.
                guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                              channels: AVAudioChannelCount(channels), interleaved: false),
                      let fresh = AudioBufferPool(format: fmt, frameCapacity: AVAudioFrameCount(max(frames, Int(AudioBufferPool.defaultFrameCapacity)))) else {
                    g.unsupported += 1
                    return out
                }
                out.stale = g.accumulator
                g.pool = fresh; g.poolRebuilds += 1; g.accumulator = nil
            }
            guard let pool = g.pool else { return out }
            var acc = g.accumulator
            if acc == nil {
                guard let fresh = pool.leaseEmpty() else { g.drops += 1; return out }   // drop the NEWEST, never overwrite
                acc = fresh
            }
            if let cur = acc, !cur.append(abl: list, frames: frames) {
                // The slot cannot take this callback too: ship what it holds and start a fresh slot.
                if cur.frames > 0 { out.stale = cur }
                g.accumulator = nil
                guard let fresh = pool.leaseEmpty() else { g.drops += 1; return out }
                guard fresh.append(abl: list, frames: frames) else { g.unsupported += 1; return out }
                acc = fresh
            }
            guard let lease = acc else { return out }
            if Double(lease.frames) >= chunkFrames {
                g.accumulator = nil
                out.ship = lease
            } else {
                g.accumulator = lease
            }
            return out
        }
        guard let outcome else { lockMisses &+= 1; return }
        guard let c = outcome.cont else { return }
        if let stale = outcome.stale, stale.frames > 0 { yieldCounting(stale, c) }
        if let ship = outcome.ship, ship.frames > 0 { yieldCounting(ship, c) }
    }

    /// Per-sub-block RMS -> levels (input estimator and its peak-hold). Shared by the mic tap and by harness-injected
    /// audio, so the barge-in gate sees the same estimator whichever way audio arrives (A02b).
    private func publishLevels(_ ch0: UnsafeMutablePointer<Float>, frames: Int, rate: Double, sampleTime: Double?, nowSec: Double, silent: Bool = false, suppress: Bool = true) {
        let n = AudioLevels.subBlockCount(frames: frames, sampleRate: rate)
        guard n > 0 else { return }
        let per = frames / n
        let base = (sampleTime ?? nowSec * rate) / rate
        let threshold = silent || !suppress ? nil : suppressionThreshold(nowSec: nowSec)
        for i in 0..<n {
            let start = i * per
            let len = i == n - 1 ? frames - start : per
            var r = silent ? 0 : AudioLevels.rms(ch0 + start, count: len)
            // The barge-in gate's detectors (peak rings, echo return) read the block as the canceller delivered it; the
            // recogniser and the published level read it after the residual echo suppressor (a detector before the gate).
            let detected = r
            if !silent, suppress, lastSuppression != nil, suppressor.process(ch0 + start, frames: len, sampleRate: rate, level: AudioLevels.normalizedUncapped(rms: r), threshold: threshold) {
                r = AudioLevels.rms(ch0 + start, count: len)
            }
            // Each sub-block at its own moment (the buffer ends at `nowSec`), so a long buffer fills every level bucket it spans.
            levels.publishInput(rms: r, gateRMS: detected, sampleTimeSec: base + Double(start) / rate, wallSec: nowSec - Double(frames - start - len) / rate)
            inputRMS = r
        }
    }

    /// DEBUG harness: audio injected into the STT stream (`inject_audio`, echo loopback). The mic stays muted;
    /// the level estimator still sees the buffer, and the buffer reaches STT exactly like injected audio did.
    func ingestInjected(_ buffer: AVAudioPCMBuffer, yieldToSTT: Bool = true) {
        if let ch = buffer.floatChannelData, buffer.frameLength > 0 {
            // Injected buffers arrive when they start, mic buffers when they end.
            publishLevels(ch[0], frames: Int(buffer.frameLength), rate: buffer.format.sampleRate, sampleTime: nil,
                          nowSec: CFAbsoluteTimeGetCurrent() + Double(buffer.frameLength) / buffer.format.sampleRate, suppress: false)
        }
        if yieldToSTT, let c = guarded.withLock({ $0.inputContinuation }) { c.yield(PooledAudio(buffer)) }
    }

    private func yieldCounting(_ item: PooledAudio, _ c: AsyncStream<PooledAudio>.Continuation) {
        if case .dropped = c.yield(item) {
            _ = guarded.withLockIfAvailable { $0.streamDrops += 1 } ?? { lockMisses &+= 1 }()
        }
    }
}

/// Single shared AVAudioEngine for both STT input and TTS output.
/// VP (Voice Processing) is enabled when input capture starts, providing hardware AEC.
///
/// Playback rules (A02a):
/// - `stopPlayback()` never calls `play()`: `AVAudioPlayerNode.play()` on a non-running engine raises an
///   uncatchable NSException. The only places that call `play()` are `ensurePlayerPlaying()`, which refuses to
///   run unless the engine is running, reached from `restartEngine` and from `scheduleTTSBuffer`.
/// - Every scheduled buffer carries the `playbackEpoch`; completions from an older epoch are ignored.
/// - Engine restarts are serialized (`isReconfiguring`), coalesced (150 ms debounce) and idempotent for taps.
@MainActor
final class SharedAudioEngine: ObservableObject {
    enum MicPermission: String { case undetermined, granted, denied }

    @Published var isRunning: Bool = false
    @Published var error: String?
    /// True when hardware echo cancellation (voice processing) is active on the live engine.
    @Published private(set) var aecActive: Bool = false
    @Published private(set) var micPermission: MicPermission = .undetermined

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    /// Sink node that receives the mic audio (see `installInputTap`).
    private var inputSink: AVAudioSinkNode?
    private var queuedBuffers = 0
    private var inputCaptureActive = false
    private var inputTapInstalled = false
    private var playerTapInstalled = false
    /// VP was successfully enabled on the engine's IO nodes (it stays enabled after capture ends).
    private var vpEnabled = false
    /// Debug override (harness `set_aec`): false builds the graph without voice processing, so the phone's own
    /// speaker reaches the mic uncancelled (`aecActive` false). Always true outside that test.
    var voiceProcessingAllowed = true

    /// Bumped by `stopPlayback()`; completion handlers captured under an older epoch are ignored.
    private(set) var playbackEpoch = 0
    /// Barge-in gate timestamps (`CFAbsoluteTime`, 0 = never): start of the current speech burst, end of the last
    /// one, and the last engine (re)start / VP toggle.
    private(set) var lastSpeechStartAt: CFAbsoluteTime = 0
    private(set) var lastSpeechEndAt: CFAbsoluteTime = 0 { didSet { bridge.lastPlaybackEndAt = lastSpeechEndAt } }
    private(set) var lastRestartAt: CFAbsoluteTime = 0
    /// Allowed TTS speed (AU02): time-stretch with pitch preserved.
    nonisolated static let rateRange: ClosedRange<Double> = 0.75...1.5
    nonisolated static func clampRate(_ r: Double) -> Double {
        r.isFinite ? min(max(r, rateRange.lowerBound), rateRange.upperBound) : 1.0
    }
    /// Playback rate (AU02): drives the `AVAudioUnitTimePitch` node (pitch stays 0 cents) and the completion
    /// watchdog. Clamped to `rateRange`.
    var playbackRate: Double = 1.0 {
        didSet {
            let c = Self.clampRate(playbackRate)
            if c != playbackRate { playbackRate = c; return }
            timePitch?.rate = Float(c)
        }
    }
    /// The time-pitch (speed, +150 cents with the companion effect on).
    private var timePitch: AVAudioUnitTimePitch?
    private var companionEQ: AVAudioUnitEQ?
    private var companion: CompanionNodes?
    /// Companion voice (plan 2.6): live switches, written to the units' atomics. Set from `SettingsStore.apply`.
    var companionEffect = true {
        didSet { companion?.control.effectOn.store(companionEffect ? 1 : 0, ordering: .relaxed); applyCompanionNodes() }
    }
    var breathing = true {
        didSet { companion?.control.breathing.store(breathing ? 1 : 0, ordering: .relaxed) }
    }
    /// The output RMS tap is installed on the main mixer (after the time-stretch, before the hardware).
    private var outputTapInstalled = false
    private var outputMeter: OutputLevelMeter?
    /// Wall-clock estimate of when the queued audio finishes, updated on every scheduled buffer.
    private(set) var estimatedPlaybackEnd: CFAbsoluteTime = 0

    /// Set while the engine graph is being torn down/rebuilt so our own VP toggling and restarts do not
    /// re-enter through `AVAudioEngineConfigurationChange`.
    private(set) var isReconfiguring = false
    private var ignoreConfigChangesUntil: CFAbsoluteTime = 0
    private var restartDebounce: Task<Void, Never>?
    private var intervalLogTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// Engine restarts completed since launch (log `[audio] restart count=<n>`).
    private(set) var restartCount = 0
    /// The session/engine went down and has not been restarted yet.
    private(set) var needsRestart = false

    /// The engine/session went down (interruption, route change, config change). Called immediately, before
    /// the restart, after playback was stopped.
    var onEngineInterrupted: ((String) -> Void)?
    /// The engine was restarted (or failed to). Called on the MainActor.
    var onEngineRestarted: ((Bool) -> Void)?

    /// Thread-safe bridge between MainActor and the real-time audio thread.
    let bridge = AudioBridge()

    let ttsFormat: AVAudioFormat

    static let debounceMs = 150
    static let postRestartQuietSeconds = 0.4

    init() {
        ttsFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24000, // PocketTTS sample rate
            channels: 1,
            interleaved: false
        )!
    }

    /// Whether TTS is currently playing.
    var isSpeaking: Bool { bridge.isSpeaking }
    var engineIsRunning: Bool { engine?.isRunning ?? false }
    var isInputCaptureActive: Bool { inputCaptureActive }
    var isInputTapInstalled: Bool { inputTapInstalled }
    var isPlayerTapInstalled: Bool { playerTapInstalled }
    var isOutputTapInstalled: Bool { outputTapInstalled }
    var debugTimePitchRate: Float { timePitch?.rate ?? 0 }
    var debugTimePitchPitch: Float { timePitch?.pitch ?? 0 }
    var queuedBufferCount: Int { queuedBuffers }

    // MARK: - Permissions

    /// Explicit microphone permission request at start (iOS 17 `AVAudioApplication`).
    @discardableResult
    func requestMicPermission() async -> MicPermission {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: micPermission = .granted
        case .denied: micPermission = .denied
        default:
            let granted = await AVAudioApplication.requestRecordPermission()
            micPermission = granted ? .granted : .denied
        }
        logger.info("[audio] mic permission=\(micPermission.rawValue)")
        return micPermission
    }

    // MARK: - Lifecycle

    /// Production category options. `.allowBluetooth` (HFP) makes a Bluetooth headset's mic a valid input, which
    /// then runs at 16 kHz mono; the engine rebuilds its tap/pool on the route change.
    static let sessionOptions: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]

    /// Snapshot of the session route for harness evidence.
    var routeSnapshot: [String: Any] {
        let s = AVAudioSession.sharedInstance()
        func d(_ p: AVAudioSessionPortDescription) -> [String: String] { ["type": p.portType.rawValue, "name": p.portName] }
        let inRate: Double = (engineIsRunning && inputCaptureActive) ? (engine?.inputNode.outputFormat(forBus: 0).sampleRate ?? 0) : 0
        return ["inputs": s.currentRoute.inputs.map(d), "outputs": s.currentRoute.outputs.map(d),
                "availableInputs": (s.availableInputs ?? []).map(d),
                "sessionSampleRate": s.sampleRate, "inputNodeRate": inRate,
                "options": s.categoryOptions.rawValue, "allowsBluetooth": s.categoryOptions.contains(.allowBluetooth)]
    }

    /// Prefer an input port type (e.g. bluetoothHFP); nil clears the preference.
    func preferInput(portType: AVAudioSession.Port?) throws {
        let s = AVAudioSession.sharedInstance()
        if let t = portType {
            guard let port = s.availableInputs?.first(where: { $0.portType == t }) else {
                throw NSError(domain: "audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "no available input of type \(t.rawValue)"])
            }
            try s.setPreferredInput(port)
        } else { try s.setPreferredInput(nil) }
    }

    /// Start the audio engine for TTS playback. Call once during app init.
    func start() {
        guard engine == nil else { return }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: Self.sessionOptions)
            Self.applyPreferredIO(session)
            try session.setActive(true)

            let eng = AVAudioEngine()

            // Set up player node for TTS output
            let player = AVAudioPlayerNode()
            eng.attach(player)
            let tp = AVAudioUnitTimePitch()
            eng.attach(tp)
            let nodes = companion ?? CompanionNodes()
            if let nodes {
                let eq = AVAudioUnitEQ(numberOfBands: 3)
                eng.attach(eq)
                eng.attach(nodes.stage); eng.attach(nodes.loudness)
                companionEQ = eq; companion = nodes
                Self.configureCompanionNodes(eq: eq)
                nodes.control.effectOn.store(companionEffect ? 1 : 0, ordering: .relaxed)
                nodes.control.breathing.store(breathing ? 1 : 0, ordering: .relaxed)
            } else {
                logger.error("[audio] companion units unavailable: speaking without the effect")
            }
            self.timePitch = tp
            connectTTSGraph(eng, player: player)

            self.engine = eng
            self.playerNode = player
            player.volume = playbackGain

            installObserversIfNeeded()
            guard restartEngine(reason: "start", countsAsRestart: false) else {
                throw AudioEngineError.startFailed
            }
            logger.info("[audio] SharedAudioEngine started (TTS ready)")
        } catch {
            self.error = "Audio engine start failed: \(error.localizedDescription)"
            logger.error("[audio] SharedAudioEngine start failed: \(error.localizedDescription)")
        }
    }

    /// The residual echo suppressor runs while the canceller does, with the barge-in gate's floor and margin (see `ResidualEchoSuppressor`).
    private func refreshEchoSuppression() {
        let gate = SettingsStore.shared.audio.bargeConfig
        bridge.echoSuppression = aecActive
            ? ResidualEchoSuppressor.Settings(floor: gate.inputFloor, margin: gate.margin, holdSeconds: gate.outputWindowMs / 1000)
            : nil
    }

    /// Playback gain (0...1) applied on the player node, i.e. upstream of the output tap and the AEC reference, so the
    /// level meter and the canceller see exactly what is heard. 1 = normal.
    private(set) var playbackGain: Float = 1 { didSet { bridge.setDuckDrop(forPlaybackGain: playbackGain) } }
    private var gainRamp: Task<Void, Never>?

    /// Ramps the playback gain to `target` over `rampMs` (0 = immediately). Used to duck the assistant while the user
    /// speaks over it (A02b) and to restore it when no interruption follows.
    func setPlaybackGain(_ target: Float, rampMs: Double) {
        gainRamp?.cancel()
        gainRamp = nil
        let to = min(max(target, 0), 1)
        let from = playbackGain
        guard rampMs > 0, from != to else {
            playbackGain = to
            playerNode?.volume = to
            return
        }
        let steps = max(Int(rampMs / 15), 1)
        gainRamp = Task { [weak self] in
            for i in 1...steps {
                try? await Task.sleep(for: .milliseconds(rampMs / Double(steps)))
                guard let self, !Task.isCancelled else { return }
                let g = from + (to - from) * Float(i) / Float(steps)
                self.playbackGain = g
                self.playerNode?.volume = g
            }
        }
    }

    func stop() {
        gainRamp?.cancel()
        gainRamp = nil
        endInputCapture()
        intervalLogTask?.cancel()
        restartDebounce?.cancel()
        restartDebounce = nil
        playerNode?.stop()
        if let eng = engine { removeOutputTap(eng) }
        engine?.stop()
        engine = nil
        inputSink = nil
        playerNode = nil
        timePitch = nil; companionEQ = nil; companion = nil
        bridge.levels.clearOutput()
        isRunning = false
        aecActive = false
        refreshEchoSuppression()
        queuedBuffers = 0
        playbackEpoch += 1
        bridge.isSpeaking = false
        bridge.inputContinuation = nil
        logger.info("[audio] SharedAudioEngine stopped")
    }

    // MARK: - Companion voice graph (plan 2.1)

    /// player -> CompanionStage -> time-pitch (+150 cents) -> EQ -> loudness stage (plan 2.5) -> mixer. Without the companion
    /// units the player feeds the single time-pitch node as before.
    private func connectTTSGraph(_ eng: AVAudioEngine, player: AVAudioPlayerNode) {
        let mixer = eng.mainMixerNode
        guard let a = timePitch, let eq = companionEQ, let nodes = companion else {
            if let tp = timePitch {
                eng.connect(player, to: tp, format: ttsFormat)
                eng.connect(tp, to: mixer, format: ttsFormat)
                tp.rate = Float(playbackRate)
                tp.pitch = 0
            } else {
                eng.connect(player, to: mixer, format: ttsFormat)
            }
            return
        }
        eng.connect(player, to: nodes.stage, format: ttsFormat)
        eng.connect(nodes.stage, to: a, format: ttsFormat)
        eng.connect(a, to: eq, format: ttsFormat)
        eng.connect(eq, to: nodes.loudness, format: ttsFormat)
        eng.connect(nodes.loudness, to: mixer, format: ttsFormat)
        a.rate = Float(playbackRate)
        applyCompanionNodes()
    }

    /// The EQ of the prototype's `hybridGraph` (plan 2.1).
    private static func configureCompanionNodes(eq: AVAudioUnitEQ) {
        let bands: [(AVAudioUnitEQFilterType, Float, Float, Float)] = [(.highPass, 110, 0.7, 0), (.parametric, 4000, 1.0, 2.5), (.highShelf, 9000, 0.7, 1.5)]
        for (i, b) in bands.enumerated() {
            eq.bands[i].filterType = b.0; eq.bands[i].frequency = b.1; eq.bands[i].bandwidth = b.2; eq.bands[i].gain = b.3; eq.bands[i].bypass = false
        }
    }

    /// The parts of the effect that are not in the units: pitch A and the EQ switch at once (plan 2.3). Off: pitch 0, every
    /// band bypassed.
    private func applyCompanionNodes() {
        guard let a = timePitch, let eq = companionEQ else { return }
        a.pitch = companionEffect ? 150 : 0
        for band in eq.bands { band.bypass = !companionEffect }
    }

    /// A reply starts (plan 2.4): the effect restarts at the same point of its cycle. Called by `VoicePipeline` for the
    /// first segment of a turn revision and by the voice preview.
    func beginReply() { companion?.control.requestReset() }

    // MARK: - Engine (re)start

    /// The single place that tears down and rebuilds the graph: stops the engine, (re)applies voice processing,
    /// reconnects the player, re-installs the input tap (idempotently) if capture is wanted, starts the engine and,
    /// only if it is running, starts the player node. Returns whether the engine is running afterwards.
    @discardableResult
    func restartEngine(reason: String, countsAsRestart: Bool = true) -> Bool {
        guard let eng = engine, let player = playerNode else { return false }
        isReconfiguring = true
        defer {
            isReconfiguring = false
            ignoreConfigChangesUntil = CFAbsoluteTimeGetCurrent() + Self.postRestartQuietSeconds
        }

        player.stop()
        eng.stop()
        removeInputTap(eng)
        removePlayerTap(player)
        removeOutputTap(eng)

        if inputCaptureActive {
            // Enable VP on both input and output for hardware AEC. Must be set while the engine is stopped.
            do {
                try eng.inputNode.setVoiceProcessingEnabled(voiceProcessingAllowed)
                try eng.outputNode.setVoiceProcessingEnabled(voiceProcessingAllowed)
                vpEnabled = eng.inputNode.isVoiceProcessingEnabled && eng.outputNode.isVoiceProcessingEnabled
                logger.info("[audio] voice processing AEC enabled=\(vpEnabled)")
            } catch {
                logger.warning("[audio] voice processing not available: \(error.localizedDescription)")
            }
        }
        Self.applyPreferredIO(AVAudioSession.sharedInstance())
        // VP toggling can reset the graph: always reconnect while stopped.
        connectTTSGraph(eng, player: player)
        installOutputTap(eng)
        if inputCaptureActive { installInputTap(eng) }
        installPlayerTap(player)

        eng.prepare()
        do {
            try eng.start()
        } catch {
            logger.error("[audio] engine start failed reason=\(reason): \(error.localizedDescription)")
            self.error = "Audio engine start failed: \(error.localizedDescription)"
        }
        let running = eng.isRunning
        if running { ensurePlayerPlaying() }
        // A fresh VP unit starts with an unadapted echo canceller: give it a reference before the first speech.
        if running && vpEnabled && inputCaptureActive { primeEchoCanceller() }
        isRunning = running
        aecActive = running && vpEnabled
        refreshEchoSuppression()
        needsRestart = !running
        if countsAsRestart { restartCount += 1 }
        lastRestartAt = CFAbsoluteTimeGetCurrent()   // no barge-in for `graceMs` after every (re)start / VP toggle
        let rate = running && inputCaptureActive ? eng.inputNode.outputFormat(forBus: 0).sampleRate : 0
        logger.info("[audio] restart count=\(restartCount) reason=\(reason) running=\(running) aecActive=\(aecActive) inputRate=\(Int(rate)) ioBufferMs=\(String(format: "%.1f", AVAudioSession.sharedInstance().ioBufferDuration * 1000))")
        return running
    }

    /// R3-16: ask for a short IO buffer (`audio.preferredIOBufferMs`) and the hardware rate, then log what the OS
    /// actually granted (`[audio.in] io preferred_ms= actual_ms= rate=`). The OS may refuse; the achieved
    /// callback interval is what `audio_levels` reports and what the face smoothing is designed around.
    static func applyPreferredIO(_ session: AVAudioSession) {
        let ms = SettingsStore.shared.audio.preferredIOBufferMs
        do {
            try session.setPreferredIOBufferDuration(ms / 1000)
            try session.setPreferredSampleRate(48_000)
        } catch {
            logger.warning("[audio.in] preferred IO not applied: \(error.localizedDescription)")
        }
        logger.info("[audio.in] io preferred_ms=\(String(format: "%.1f", ms)) actual_ms=\(String(format: "%.1f", session.ioBufferDuration * 1000)) rate=\(Int(session.sampleRate))")
    }

    /// Periodic `[audio.in] interval_ms=` line (mean/p95/max wall-clock gap between tap callbacks), emitted off
    /// the audio thread while capture is active.
    private func startIntervalLogging() {
        intervalLogTask?.cancel()
        intervalLogTask = Task { [weak self] in
            var wait = 1.5
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !Task.isCancelled, self.inputCaptureActive else { return }
                let st = self.bridge.levels.callbackIntervals
                let sp = self.bridge.levels.levelSpacingMs
                let io = AVAudioSession.sharedInstance().ioBufferDuration * 1000
                logger.info("[audio.in] interval_ms=\(String(format: "%.1f", st.meanMs)) p95=\(String(format: "%.1f", st.p95Ms)) max=\(String(format: "%.1f", st.maxMs)) level_step_ms=\(String(format: "%.1f", sp.mean)) io_ms=\(String(format: "%.1f", io)) pool=\(self.bridge.poolFormat) drops=\(self.bridge.drops) stream_drops=\(self.bridge.streamDrops)")
                wait = 10
            }
        }
    }

    private func installInputTap(_ eng: AVAudioEngine) {
        // Idempotent: never stack a second tap on bus 0 (installTap raises an NSException if one exists).
        removeInputTap(eng)
        let audioBridge = self.bridge
        // The pool is keyed by format and rebuilt on every install (route change, HFP 16 kHz, VP toggle).
        let inFormat = eng.inputNode.outputFormat(forBus: 0)
        let valid = inFormat.sampleRate > 0 && inFormat.channelCount > 0
        audioBridge.resetPool(format: valid ? inFormat : nil)
        // With voice processing on, `installTap` on the input node (or on a mixer behind it) is delivered in
        // 100 ms blocks whatever `bufferSize` says (measured on device: 4800 frames at 48 kHz, 10 callbacks/s),
        // which is too coarse for the face. An `AVAudioSinkNode` is called once per render quantum instead.
        let tapFormat = valid ? inFormat : nil
        let tapRate = tapFormat?.sampleRate ?? 0
        let sink = AVAudioSinkNode { timestamp, frameCount, abl in
            guard tapRate > 0 else { return noErr }
            let st: Double? = timestamp.pointee.mFlags.contains(.sampleTimeValid) ? timestamp.pointee.mSampleTime : nil
            audioBridge.ingest(abl: abl, frames: Int(frameCount), sampleRate: tapRate, sampleTime: st)
            return noErr
        }
        eng.attach(sink)
        eng.connect(eng.inputNode, to: sink, format: tapFormat)
        inputSink = sink
        inputTapInstalled = true
    }

    /// The player-node tap is kept (barge state reports it) but carries no audio logic: the echo-injection test hook
    /// now taps the main mixer (after the time-stretch) so the loopback echo lines up with the output level.
    private func installPlayerTap(_ player: AVAudioPlayerNode) {
        removePlayerTap(player)
        player.installTap(onBus: 0, bufferSize: 480, format: ttsFormat) { _, _ in }
        playerTapInstalled = true
    }

    private func removePlayerTap(_ player: AVAudioPlayerNode) {
        player.removeTap(onBus: 0)
        playerTapInstalled = false
    }

    /// Output RMS tap on the main mixer: it sees exactly the time-stretched audio on its way to the hardware, so
    /// the level (and the face driven by it) stays aligned with what is heard at any rate. Idempotent: the old tap
    /// is removed first, because `installTap` on an occupied bus raises an NSException.
    private func installOutputTap(_ eng: AVAudioEngine) {
        removeOutputTap(eng)
        let mixer = eng.mainMixerNode
        let rate = mixer.outputFormat(forBus: 0).sampleRate
        let meter = OutputLevelMeter(levels: bridge.levels)
        outputMeter = meter
        // 1/30 s blocks so each callback is one published level; the OS may deliver other sizes (the meter
        // re-windows them).
        let hint = AVAudioFrameCount(max(OutputLevelMeter.windowFrames(sampleRate: rate > 0 ? rate : 48_000), 256))
        let bridge = self.bridge
        #if DEBUG
        let post: PostChainCapture? = PostChainCapture(sampleRate: rate > 0 ? rate : 48_000)   // diagnostics only: no 11 MB buffer in release
        postCapture = post
        #else
        let post: PostChainCapture? = nil
        #endif
        mixer.installTap(onBus: 0, bufferSize: hint, format: nil) { buffer, _ in
            guard let ch = buffer.floatChannelData else { return }
            post?.append(ch[0], frames: Int(buffer.frameLength), sampleRate: buffer.format.sampleRate)
            meter.process(ch[0], frames: Int(buffer.frameLength), sampleRate: buffer.format.sampleRate)
            // A02b test hook: loop the audio that is about to be heard back into the STT input at `echoGain`, from the
            // same point the output level is measured, so echo and gate reference stay time-aligned at any rate.
            if let gain = bridge.echoGain, buffer.frameLength > 0,
               let mono = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1),
               let copy = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength), let dst = copy.floatChannelData {
                copy.frameLength = buffer.frameLength
                for i in 0..<Int(buffer.frameLength) { dst[0][i] = ch[0][i] * gain }
                bridge.ingestInjected(copy)
            }
        }
        outputTapInstalled = true
        logger.info("[audio.out] tap installed rate=\(Int(rate)) hint=\(hint)")
    }

    private func removeOutputTap(_ eng: AVAudioEngine) {
        if outputTapInstalled { eng.mainMixerNode.removeTap(onBus: 0) }
        outputTapInstalled = false
        outputMeter = nil
        postCapture = nil
    }

    private func removeInputTap(_ eng: AVAudioEngine) {
        if let sink = inputSink {
            eng.disconnectNodeInput(sink)
            eng.detach(sink)
            inputSink = nil
        }
        inputTapInstalled = false
    }

    /// Seconds of the AEC priming signal and its RMS (about -40 dBFS: not audible as speech, enough excitation for the
    /// canceller's adaptive filter to learn the speaker-to-mic path).
    nonisolated static let primeSeconds = 0.6
    nonisolated static let primeRMS: Float = 0.01

    /// Voice-processing AEC needs excitation on its reference path to converge; without it the first spoken
    /// samples after VP starts leak into the mic (cold-start onset peak). Plays low-level noise through the normal
    /// player path (so it is the same signal the canceller references) and keeps it out of the output meter.
    private func primeEchoCanceller() {
        guard let node = playerNode, engine?.isRunning == true else { return }
        let frames = Int(Self.primeSeconds * ttsFormat.sampleRate)
        guard let buf = AVAudioPCMBuffer(pcmFormat: ttsFormat, frameCapacity: AVAudioFrameCount(frames)),
              let ch = buf.floatChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        var seed: UInt32 = 0x9E3779B9
        let amp = Self.primeRMS * Float(3.0).squareRoot()   // uniform noise: rms = amp / sqrt(3)
        let fade = Int(0.05 * ttsFormat.sampleRate)
        for i in 0..<frames {
            seed = seed &* 1664525 &+ 1013904223
            let u = Float(seed >> 8) / Float(1 << 24) * 2 - 1
            let env = min(1, Float(min(i, frames - 1 - i)) / Float(fade))
            ch[i] = u * amp * env
        }
        outputMeter?.setMuted(true)
        let meter = outputMeter
        node.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { _ in meter?.setMuted(false) }
        logger.info("[audio] AEC primed \(Int(Self.primeSeconds * 1000)) ms")
    }

    /// The only caller of `AVAudioPlayerNode.play()`. Never plays a node whose engine is not running.
    private func ensurePlayerPlaying() {
        guard let eng = engine, eng.isRunning, let node = playerNode else { return }
        if !node.isPlaying { node.play() }
        noteAudible()
    }

    /// Audio is playing again: closes the silence that began when the queue ran empty (whichever way playback resumed).
    private func noteAudible() {
        guard dryAt > 0, queuedBuffers > 0 else { return }
        silenceSeconds.append(CFAbsoluteTimeGetCurrent() - dryAt); dryAt = 0
    }

    // MARK: - Interruption / route / config change recovery

    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            MainActor.assumeIsolated {
                guard let self, let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                let resume = AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume)
                self.handleInterruption(type: type, shouldResume: resume)
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                guard let self, let raw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
                self.handleRouteChange(reason: reason)
            }
        })
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        })
    }

    func handleInterruption(type: AVAudioSession.InterruptionType, shouldResume: Bool) {
        switch type {
        case .began:
            logger.info("[audio] interruption began")
            engineWentDown(reason: "interruption")
            needsRestart = true
        case .ended:
            restartDebounce?.cancel()
            restartDebounce = nil
            guard shouldResume else {
                // Stay down; the next toggle (or foreground) recovers through `recoverEngine`, which reactivates
                // the session first.
                needsRestart = true
                logger.info("[audio] interruption ended restarted=false shouldResume=false")
                return
            }
            let ok = recoverEngine(reason: "interruption-ended")
            logger.info("[audio] interruption ended restarted=\(ok)")
            onEngineRestarted?(ok)
            if !ok { scheduleRetry(attempt: 1) }
        @unknown default:
            break
        }
    }

    func handleRouteChange(reason: AVAudioSession.RouteChangeReason) {
        // Only a real device change matters. `.routeConfigurationChange` / `.categoryChange` are posted by our own
        // VP toggling right after `begin-capture` (verified on device: it re-entered a second restart), and
        // wake-from-sleep is irrelevant.
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .override:
            logger.info("[audio] route change reason=\(reason.rawValue)")
            engineWentDown(reason: "route-change")
            scheduleRestart(reason: "route-change")
        default:
            logger.info("[audio] route notification reason=\(reason.rawValue) (no recovery needed)")
        }
    }

    func handleConfigurationChange() {
        let now = CFAbsoluteTimeGetCurrent()
        guard !isReconfiguring, now >= ignoreConfigChangesUntil else {
            // Probably self-induced, but a real change inside the quiet window must not be lost: re-check once
            // the window expires and restart only if the engine is actually down.
            logger.debug("[audio] config change inside quiet window; deferred check")
            let wait = max(ignoreConfigChangesUntil - now, 0) + 0.05
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !self.isReconfiguring, self.engine != nil, !self.engineIsRunning,
                      self.restartDebounce == nil else { return }
                logger.info("[audio] deferred config check: engine down, restarting")
                self.engineWentDown(reason: "config-change-deferred")
                self.scheduleRestart(reason: "config-change-deferred")
            }
            return
        }
        logger.info("[audio] engine configuration change")
        engineWentDown(reason: "config-change")
        scheduleRestart(reason: "config-change")
    }

    /// Stops playback (epoch++) and tells the pipeline to drop its turn.
    private func engineWentDown(reason: String) {
        stopPlayback()
        onEngineInterrupted?(reason)
    }

    /// Coalesces bursts of route/config notifications into exactly one restart.
    private func scheduleRestart(reason: String) {
        restartDebounce?.cancel()
        restartDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.debounceMs))
            guard !Task.isCancelled, let self else { return }
            self.restartDebounce = nil
            let ok = self.recoverEngine(reason: reason)
            self.onEngineRestarted?(ok)
            if !ok { self.scheduleRetry(attempt: 1) }
        }
    }

    /// Recovery entry point for every path that follows an interruption: reactivates the audio session first
    /// (it is usually inactive after a call), then rebuilds the graph once.
    @discardableResult
    func recoverEngine(reason: String) -> Bool {
        if debugFailRecoveries > 0 {
            debugFailRecoveries -= 1
            logger.warning("[audio] debug: forced recovery failure reason=\(reason)")
            needsRestart = true
            return false
        }
        do { try AVAudioSession.sharedInstance().setActive(true) } catch {
            logger.warning("[audio] session reactivation failed reason=\(reason): \(error.localizedDescription)")
            needsRestart = true
            return false
        }
        return restartEngine(reason: reason)
    }

    static let maxRetries = 3

    /// Bounded retry with backoff (0.5 s, 1 s, 2 s) after a failed recovery. The pipeline stays `.interrupted`
    /// until one succeeds; after the last attempt only a manual toggle retries.
    private func scheduleRetry(attempt: Int) {
        guard attempt <= Self.maxRetries else {
            logger.error("[audio] recovery gave up after \(Self.maxRetries) retries")
            return
        }
        restartDebounce?.cancel()
        let delay = 0.5 * pow(2.0, Double(attempt - 1))
        restartDebounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.restartDebounce = nil
            let ok = self.recoverEngine(reason: "retry-\(attempt)")
            logger.info("[audio] retry \(attempt) ok=\(ok)")
            if ok { self.onEngineRestarted?(true) } else { self.scheduleRetry(attempt: attempt + 1) }
        }
    }

    // MARK: - STT (Input Capture)

    /// Start capturing mic input with Voice Processing AEC.
    /// Rebuilds the graph once so the tap is installed with a valid (VP) format.
    func beginInputCapture() {
        guard engine != nil, !inputCaptureActive else { return }
        if micPermission == .denied {
            error = "Microphone access denied"
            logger.error("[audio] input capture refused: mic permission denied")
            return
        }
        inputCaptureActive = true
        if restartEngine(reason: "begin-capture", countsAsRestart: true) {
            logger.info("[audio] input capture started aecActive=\(aecActive)")
            startIntervalLogging()
        } else {
            inputCaptureActive = false
            self.error = "Mic capture failed: engine did not start"
            logger.error("[audio] input capture failed: engine not running")
        }
    }

    /// Stop capturing mic input. Engine keeps running for TTS.
    func endInputCapture() {
        guard let eng = engine, inputCaptureActive else { return }
        removeInputTap(eng)
        inputCaptureActive = false
        intervalLogTask?.cancel()
        intervalLogTask = nil
        bridge.inputContinuation = nil
        bridge.clearAccumulator()
        logger.info("[audio] input capture stopped")
    }

    // MARK: - TTS (Playback)

    /// Schedule a TTS audio buffer for playback.
    /// `onPlayedBack` runs from the buffer's `.dataPlayedBack` handler (the turn flow's acknowledgement), never after a stop.
    func scheduleTTSBuffer(_ samples: [Float], onPlayedBack: (@MainActor () -> Void)? = nil) {
        guard !samples.isEmpty, let node = playerNode else { return }
        if !(engine?.isRunning ?? false) {
            // The engine went down (interruption without resume): bring it back before scheduling.
            guard restartEngine(reason: "schedule-while-down") else { return }
        }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: ttsFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channelData = buffer.floatChannelData {
            samples.withUnsafeBufferPointer { src in
                channelData[0].update(from: src.baseAddress!, count: samples.count)
            }
        }

        if queuedBuffers == 0 { refreshEchoSuppression() }   // the gate settings in force when a reply starts
        if queuedBuffers == 0 {   // speech onset from silence: 5 ms ramp, no step into the canceller
            let ramp = min(Int(0.005 * ttsFormat.sampleRate), samples.count)
            if let d = buffer.floatChannelData?[0] { for i in 0..<ramp { d[i] *= Float(i) / Float(ramp) } }
        }
        recordCapture(samples)
        beginHoldIfDry()
        let epoch = playbackEpoch
        let nowT = CFAbsoluteTimeGetCurrent()
        // A new burst starts when nothing played for >0.5 s; gaps between sentences stay one burst.
        if queuedBuffers == 0, nowT - lastSpeechEndAt > 0.5 || lastSpeechStartAt == 0 { lastSpeechStartAt = nowT }
        queuedBuffers += 1
        bridge.isSpeaking = true
        bridge.outputBuffersScheduled += 1

        // Watchdog estimate, re-evaluated on every buffer: end of queued audio at the current rate.
        let now = CFAbsoluteTimeGetCurrent()
        let duration = Self.playbackDuration(frames: samples.count, sampleRate: ttsFormat.sampleRate, rate: playbackRate)
        estimatedPlaybackEnd = max(estimatedPlaybackEnd, now) + duration

        let seconds = Double(samples.count) / ttsFormat.sampleRate
        queuedSeconds += seconds
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackEpoch == epoch else { return }
                onPlayedBack?()
                self.queuedSeconds = max(self.queuedSeconds - seconds, 0)
                self.queuedBuffers = max(self.queuedBuffers - 1, 0)
                if self.queuedBuffers == 0 {
                    self.ranDryMidSpeech = self.generationActive
                    self.bridge.isSpeaking = false
                    self.lastSpeechEndAt = CFAbsoluteTimeGetCurrent()
                    self.dryAt = self.lastSpeechEndAt
                }
            }
        }
        startIfLeadReached()

    }

    /// True while the player node is running (a started or resumed player; false while rebuffering or stopped).
    var isPlayerRunning: Bool { playerNode?.isPlaying ?? false }
    /// Seconds of already queued audio that must play out before a buffer scheduled now is heard, at the current rate (M03).
    var leadSeconds: Double { queuedSeconds / max(playbackRate, 0.1) }

    // MARK: - Playback lead (synthesis is not reliably faster than real time)

    /// Lead (queued seconds) a dry player needs before it may start so that playback cannot catch up with
    /// synthesis before the sentence is done: with `remaining` seconds still to synthesize at `rate` audio
    /// seconds per wall second, playback gains `remaining * (1/rate - 1)` on synthesis.
    nonisolated static func requiredLead(remaining: Double, rate: Double) -> Double {
        let r = max(rate, 0.2)
        return min(max(remaining * (1 / r - 1), minLead), maxLead)
    }
    static let minLead = 0.3, maxLead = 10.0

    /// Current start threshold (seconds of queued audio), from the outlook TTS reports with every chunk.
    private(set) var holdSeconds = SharedAudioEngine.minLead
    private var queuedSeconds = 0.0
    private var generationActive = false
    private var rebuffering = false
    /// Audible dropouts since `resetPlaybackStats()`: the player ran dry inside a sentence (`starvations`, the
    /// stutter) or between two sentences (`sentencePauses`, heard as a pause), and the longest such silence.
    private(set) var starvations = 0
    private(set) var sentencePauses = 0
    private(set) var worstPauseSeconds = 0.0
    /// Every audible silence since `resetPlaybackStats()` (seconds), the dropouts and the between-sentence pauses.
    private(set) var pauseSeconds: [Double] = []
    /// Every stretch of silence at the player inside a reply since `resetPlaybackStats()`: from the moment the queue ran empty to
    /// the moment audio is playing again, whether or not synthesis was running at the time (what the listener hears as a gap).
    private(set) var silenceSeconds: [Double] = []
    private var dryAt = 0.0
    private var chunksThisSentence = 0
    private var pausedAt = 0.0
    /// The queue emptied while a sentence was still being synthesized (a dropout), not at the end of a reply.
    private var ranDryMidSpeech = false
    func resetPlaybackStats() { starvations = 0; sentencePauses = 0; worstPauseSeconds = 0; pauseSeconds = []; silenceSeconds = []; dryAt = 0 }

    /// TTS reports how much of the sentence is still to come and how fast it is being synthesized
    /// (already divided by the playback rate and derated by the caller).
    func setSynthesisOutlook(remaining: Double, rate: Double) {
        holdSeconds = Self.requiredLead(remaining: remaining, rate: rate)
    }

    /// TTS synthesis started/ended. While it runs, a dry player waits for `holdSeconds` of lead; when it ends,
    /// whatever is queued plays out.
    func setGenerationActive(_ on: Bool) {
        generationActive = on
        if on { chunksThisSentence = 0 }
        if !on, rebuffering { resumeAfterHold() }
    }

    /// Called before scheduling a chunk. Pauses a drained node (an underrun) so the next chunks accumulate
    /// into one clean restart instead of playing out chunk by chunk with a gap after each.
    private func beginHoldIfDry() {
        guard generationActive, !rebuffering, queuedBuffers == 0 else { return }
        if let node = playerNode, node.isPlaying {
            if ranDryMidSpeech {
                if chunksThisSentence > 0 { starvations += 1 } else { sentencePauses += 1 }
                pausedAt = lastSpeechEndAt
            }
            node.pause()
        }
        rebuffering = true
    }

    private func resumeAfterHold() {
        rebuffering = false
        if pausedAt > 0 {
            let d = CFAbsoluteTimeGetCurrent() - pausedAt
            worstPauseSeconds = max(worstPauseSeconds, d); pauseSeconds.append(d); pausedAt = 0
        }
        ensurePlayerPlaying()
    }

    // MARK: - PCM capture (diagnostics)

    /// Exact PCM handed to the player node, with arrival wall time per chunk. Armed by the harness only.
    private(set) var captureOn = false
    private var capturePCM: [Float] = []
    private var captureChunks: [(t: Double, n: Int, peak: Float)] = []
    /// The post-chain capture (what the main mixer outputs, after the chain), taken by the output tap.
    private var postCapture: PostChainCapture?
    /// The post-chain capture has gone quiet for `seconds`: the effect's and the time-stretch's tails have been played.
    func postCaptureIsQuiet(lastSeconds seconds: Double) -> Bool { postCapture?.isQuiet(lastSeconds: seconds) ?? true }
    func startCapture() {
        capturePCM = []; captureChunks = []; captureOn = true; postCapture?.start()
        #if DEBUG
        companion?.control.loudnessStatsReset.wrappingIncrement(ordering: .releasing)
        companion?.control.chainCapture.start()
        #endif
    }
    /// `post` is the post-chain capture converted to 24 kHz, `postRate` the rate the tap ran at; `chain` is the loudness
    /// stage's input (the chain's output at unity level, 24 kHz, DEBUG builds only).
    func stopCapture() -> (pcm: [Float], chunks: [(t: Double, n: Int, peak: Float)], post: [Float], postRate: Double, chain: [Float]) {
        captureOn = false
        let rate = postCapture?.sampleRate ?? 0
        let raw = postCapture?.stop() ?? []
        #if DEBUG
        let chain = companion?.control.chainCapture.stop() ?? []
        #else
        let chain: [Float] = []
        #endif
        return (capturePCM, captureChunks, PostChainCapture.convert(raw, from: rate, to: ttsFormat), rate, chain)
    }
    /// What the loudness stage did since the capture started (plan 2.5).
    var loudnessStats: LoudnessStats { companion?.control.loudnessSnapshot() ?? LoudnessStats() }
    #if DEBUG
    /// Harness: the loudness stage passes the audio through untouched while set.
    var debugLoudnessBypass: Bool {
        get { (companion?.control.loudnessBypass.load(ordering: .relaxed) ?? 0) != 0 }
        set { companion?.control.loudnessBypass.store(newValue ? 1 : 0, ordering: .relaxed) }
    }
    /// Harness: the stage's render cost since the stats were reset (the capture start resets them).
    var debugLoudnessRender: [String: Any] {
        guard let c = companion?.control else { return [:] }
        let ns = c.renderNs.load(ordering: .relaxed), calls = c.renderCalls.load(ordering: .relaxed), frames = c.renderFrames.load(ordering: .relaxed)
        let audioNs = Double(frames) / CompanionVoice.sampleRate * 1e9
        return ["calls": calls, "frames": frames, "meanUsPerCall": calls > 0 ? Double(ns) / Double(calls) / 1000 : 0,
                "maxUsPerCall": Double(c.renderMaxNs.load(ordering: .relaxed)) / 1000, "cpuFractionOfAudioTime": audioNs > 0 ? Double(ns) / audioNs : 0]
    }
    #endif
    private func recordCapture(_ samples: [Float]) {
        guard captureOn else { return }
        capturePCM.append(contentsOf: samples)
        captureChunks.append((CFAbsoluteTimeGetCurrent(), samples.count, samples.reduce(0) { max($0, abs($1)) }))
    }

    /// Starts playback unless synthesis is still running and the lead is below the hold target.
    private func startIfLeadReached() {
        chunksThisSentence += 1
        if rebuffering, generationActive, queuedSeconds < holdSeconds { return }
        resumeAfterHold()
    }

    /// Stop all TTS playback immediately. Never calls `play()` (that raises an NSException on a stopped
    /// engine); the next `scheduleTTSBuffer` / `restartEngine` restarts the node.
    func stopPlayback() {
        playerNode?.stop()
        playerNode?.reset()
        timePitch?.reset()   // the stretcher holds ~200 ms of audio that would otherwise still play after the stop
        companion?.control.requestReset()   // nothing of a stopped reply rings on in the comb, the vocoder, the phases or the limiter
        outputMeter?.setMuted(false)
        bridge.levels.clearOutput()
        playbackEpoch += 1
        if queuedBuffers > 0 { lastSpeechEndAt = CFAbsoluteTimeGetCurrent() }
        queuedBuffers = 0
        queuedSeconds = 0
        rebuffering = false
        pausedAt = 0
        dryAt = 0
        generationActive = false
        holdSeconds = Self.minLead
        estimatedPlaybackEnd = 0
        bridge.isSpeaking = false
    }

    /// Wait for all queued TTS buffers (of the current epoch) to finish playing. `.dataPlayedBack` is the
    /// primary signal; the deadline is only a watchdog (`queued audio / rate + 1 s`, extended by every buffer).
    /// `interrupt` ends the wait early (returns false) when the caller has more to do, e.g. the next sentence arrived
    /// and must be synthesized while this audio still plays.
    @discardableResult
    func waitForPlaybackCompletion(interrupt: (@MainActor () -> Bool)? = nil) async -> Bool {
        let epoch = playbackEpoch
        while queuedBuffers > 0, playbackEpoch == epoch {
            try? await Task.sleep(for: .milliseconds(20))
            if Task.isCancelled { break }
            if let interrupt, interrupt() { return false }
            if CFAbsoluteTimeGetCurrent() > estimatedPlaybackEnd + 1.0 + Self.maxLead, queuedBuffers > 0, playbackEpoch == epoch {
                logger.warning("[audio] playback watchdog fired queued=\(queuedBuffers)")
                stopPlayback()   // bumps the epoch so late completions of dropped buffers are ignored
                break
            }
        }
        return true
    }

    /// Wall-clock seconds `frames` take to play at `rate` (time-pitch).
    nonisolated static func playbackDuration(frames: Int, sampleRate: Double, rate: Double) -> Double {
        Double(frames) / sampleRate / max(rate, 0.1)
    }

    // MARK: - Test hooks

    /// Format the input node currently delivers ("48000Hz/1ch"), for the harness.
    var debugTapFormat: String? {
        guard let eng = engine, inputCaptureActive else { return nil }
        let f = eng.inputNode.outputFormat(forBus: 0)
        return "\(Int(f.sampleRate))Hz/\(f.channelCount)ch"
    }

    /// Harness: the next N `recoverEngine` calls fail without touching the engine.
    var debugFailRecoveries = 0

    /// Stops the engine without any bookkeeping, as the OS does on an interruption (harness/tests).
    func debugStopEngineAbruptly() {
        playerNode?.pause()
        engine?.stop()
        isRunning = false
    }
}

enum AudioEngineError: LocalizedError {
    case startFailed
    var errorDescription: String? { "Audio engine failed to start" }
}
