import Combine
import Foundation
import UIKit

private let logger = VLog.logger("vision")

/// What the continuous-frame loop needs from the local model (a fake in tests).
@MainActor
protocol FrameEncoder: AnyObject {
    var isVisionLoaded: Bool { get }
    var isGenerating: Bool { get }
    /// The app is resigning active / backgrounded: no GPU work.
    var isInactive: Bool { get }
    var visionPath: String? { get }
    /// n_ctx of the loaded model (it can sit below the continuous-mode request after a memory warning).
    var contextTokens: Int { get }
    /// Encodes `image`; `ms` and `tokens` are the encoder's own time and image tokens, 0 when it was already encoded.
    func encodeFrame(_ image: VisionImage) async throws -> (ms: Double, tokens: Int)
    func setVisionContinuous(_ on: Bool) async throws
}

extension LocalLlamaProvider: FrameEncoder {
    var contextTokens: Int { llamaContext?.contextSize ?? contextParams.nCtx }
    func encodeFrame(_ image: VisionImage) async throws -> (ms: Double, tokens: Int) {
        guard let v = vision else { throw VisionError.notLoaded }
        let before = v.encodeCount
        _ = try await v.encode(image)
        return v.encodeCount > before ? (v.lastEncodeMs, v.lastEncodeTokens) : (0, 0)
    }
}

/// Continuous camera mode (spec 4H "Continuous", V05). While `camera.mode == .continuous` the camera delivers a 256 px frame
/// every `intervalMs`. Frames go into the 10 s `FrameWindow`; on the local paths each is also run through the vision
/// encoder as it arrives, so a turn decodes cached embeddings only. The encoder shares the `LlamaContext` actor with
/// generation and waits while a reply is generating or speech needs the SoC (`SpeechPriority.llmShouldYield`); while it
/// waits the newest frame replaces the pending one and the older one counts as dropped. In `remoteOnly` nothing is
/// encoded on the phone. Remote paths get each frame's JPEG made at capture, so a request is not delayed by it.
@MainActor
final class ContinuousFrames {
    private let local: FrameEncoder
    private let camera: CameraService
    private let llmMode: () -> LLMMode
    private let speechBusy: () -> Bool
    private let thermal: () -> ProcessInfo.ThermalState

    private(set) var window = FrameWindow()
    private(set) var stats = FrameStats()
    /// What the last turn carried (`frame_stats`).
    private(set) var lastTurn: (frames: Int, tokens: Int)?
    private(set) var active = false
    private(set) var intervalMs = 0

    private var pending: VisionImage?
    private var loop: Task<Void, Never>?
    private var transition: Task<Void, Never>?
    private var foreground = true
    /// Whether the local context is the larger continuous-mode one, as last switched; `ready`: the current transition finished.
    private var ctxContinuous = false
    private var ready = false
    private var generation = 0
    private var lastReplyEnd: TimeInterval = 0
    private var lastTakeAt: TimeInterval = 0
    /// A take happened and its reply has not completed.
    private var turnOpen = false
    /// Set when a turn took its frames, until its generation starts: the encoder stays out of the way of the prefill.
    private var holdUntil: TimeInterval = 0
    private var cancellables = Set<AnyCancellable>()

    init(local: FrameEncoder, camera: CameraService? = nil, llmMode: @escaping () -> LLMMode, speechBusy: @escaping () -> Bool,
         thermal: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }) {
        self.thermal = thermal
        self.local = local
        self.camera = camera ?? CameraService.shared
        self.llmMode = llmMode
        self.speechBusy = speechBusy
    }

    /// Follows Settings > Camera (mode, interval).
    func follow(_ store: SettingsStore) {
        observeScene()
        apply(store.camera)
        store.$camera.removeDuplicates().sink { [weak self] in self?.apply($0) }.store(in: &cancellables)
    }

    func apply(_ settings: CameraSettings) {
        let want = settings.mode == .continuous
        guard want != active || (want && settings.intervalMs != intervalMs) else { return }
        active = want
        ready = false
        intervalMs = settings.intervalMs
        generation += 1
        let gen = generation
        pending = nil
        if !want { camera.stopFrames(); window.clear() }
        let interval = settings.intervalMs
        // Transitions run one at a time: the previous one (a model reload may be in flight) is cancelled and awaited first.
        let previous = transition
        previous?.cancel()
        transition = Task { [weak self] in
            await previous?.value
            guard let self, gen == self.generation else { return }
            // n_ctx follows the mode (a vision session in continuous mode needs 4096); the reload waits for idle.
            // The decision is against the context actually loaded, so a superseded transition never skips a needed reload.
            if want != self.ctxContinuous, self.local.visionPath != nil {
                do { try await self.local.setVisionContinuous(want); self.ctxContinuous = want }
                catch { logger.error("[vision] n_ctx switch failed: \(error.localizedDescription)") }
            }
            guard gen == self.generation, want else { return }
            self.ready = true
            self.camera.onFrame = { [weak self] in self?.received($0) }
            self.startDelivery()
            logger.info("[vision] continuous on intervalMs=\(interval) llm=\(self.llmMode().rawValue)")
        }
        if !want { logger.info("[vision] continuous off") }
    }

    private func startDelivery() {
        guard active, foreground else { return }
        camera.startFrames(intervalMs: intervalMs, maxSide: VisionImageSize.frame)
    }

    /// Frames stop in the background (no camera, no Metal) and resume on return.
    func setForeground(_ on: Bool) {
        guard foreground != on else { return }
        foreground = on
        if on { if ready || transition == nil { startDelivery() } } else { camera.stopFrames(); pending = nil }
    }

    private func observeScene() {
        let nc = NotificationCenter.default
        nc.publisher(for: UIApplication.didEnterBackgroundNotification).sink { [weak self] _ in self?.setForeground(false) }.store(in: &cancellables)
        nc.publisher(for: UIApplication.willEnterForegroundNotification).sink { [weak self] _ in self?.setForeground(true) }.store(in: &cancellables)
    }

    // MARK: Capture

    func received(_ image: VisionImage) {
        guard active else { return }
        stats.captured()
        window.add(image)
        let mode = llmMode()
        if mode != .localOnly {
            Task.detached(priority: .utility) { _ = image.jpegData() }
        }
        guard mode != .remoteOnly else { return }
        if pending != nil { stats.dropped() }
        pending = image
        kick()
    }

    private func kick() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            await self?.encodeLoop()
            self?.loop = nil
        }
    }

    private var canEncode: Bool {
        guard foreground, local.isVisionLoaded, !local.isInactive, !local.isGenerating, !speechBusy() else { return false }
        if holdUntil > 0 {
            if ProcessInfo.processInfo.systemUptime < holdUntil { return false }
            holdUntil = 0
        }
        return true
    }

    private func encodeLoop() async {
        while pending != nil, !Task.isCancelled {
            guard canEncode else { try? await Task.sleep(for: .milliseconds(SpeechPriority.pollMs)); continue }
            guard let image = pending else { break }
            pending = nil
            do {
                let r = try await local.encodeFrame(image)
                stats.encoded(ms: r.ms)
                if r.tokens > 0 { measuredTokens = r.tokens }
                window.markEncoded(image.id)
                // Back-to-back encodes drive the phone from nominal to serious in ~30 s (encodes then run 1.5-2x slower): at
                // serious/critical the encoder rests as long as it ran (50% duty), so continuous mode cannot heat itself into a stall.
                if r.ms > 0, thermal().rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    try? await Task.sleep(for: .milliseconds(Int(r.ms)))
                }
            } catch {
                stats.failed()
                logger.error("[vision] frame encode failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: Turns

    /// Image tokens a frame takes: measured from the last encode, a default before any.
    var tokensPerFrame: Int {
        measuredTokens > 0 ? measuredTokens + 2 : FrameWindow.defaultTokensPerFrame
    }
    private var measuredTokens = 0

    /// The frames the next user turn carries (continuous mode only): those since the previous reply ended, within
    /// the image budget. Marks the encoder to stay out of the way until the turn's generation starts.
    func takeTurnFrames() -> [VisionImage] {
        guard active else { return [] }
        if llmMode() != .remoteOnly, !local.isVisionLoaded, local.visionPath == nil { return [] }
        let tpf = tokensPerFrame
        let frames = window.select(since: lastReplyEnd, tokensPerFrame: tpf, budget: FrameWindow.budget(contextTokens: local.contextTokens))
        // A second take in the same turn (the user's words arrived in two pieces and the first reply was cut) finds nothing new;
        // the merged message keeps the first take's frames, so the turn's record stays.
        if !(frames.isEmpty && turnOpen && lastTurn != nil) { lastTurn = (frames.count, frames.count * tpf) }
        turnOpen = true
        lastTakeAt = ProcessInfo.processInfo.systemUptime
        logger.info("[vision] turn frames=\(frames.count) tokens=\(frames.count * tpf)")
        if !frames.isEmpty { holdUntil = ProcessInfo.processInfo.systemUptime + 3 }
        return frames
    }

    /// The reply of the current turn ended (or was cut): the next turn's frames start here.
    #if DEBUG
    /// Tests: runs as if Settings > Camera were continuous, without a camera.
    func activateForTests() { active = true }
    var encodeLoopIdle: Bool { loop == nil }
    #endif

    /// A reply cut short by the user's next words (`interrupted`) ends nothing the model has not seen: the next take starts
    /// from this turn's own take, so the frames of the cut reply's time still go out and the cut turn stays open.
    func replyEnded(interrupted: Bool = false) {
        if interrupted { lastReplyEnd = max(lastReplyEnd, lastTakeAt); return }
        lastReplyEnd = ProcessInfo.processInfo.systemUptime
        turnOpen = false
    }
}
