import Combine
import Foundation

private let logger = VLog.logger("vision")

/// Continuous camera mode (spec 4H "Continuous", V05). While `camera.mode == .continuous` the camera delivers a 256 px frame
/// every `intervalMs`. Frames go into the 10 s `FrameWindow`; on the local paths each is also run through the vision
/// encoder as it arrives, so a turn decodes cached embeddings only. The encoder shares the `LlamaContext` actor with
/// generation and waits while a reply is generating or speech needs the SoC (`SpeechPriority.llmShouldYield`); while it
/// waits the newest frame replaces the pending one and the older one counts as dropped. In `remoteOnly` nothing is
/// encoded on the phone. Remote paths get each frame's JPEG made at capture, so a request is not delayed by it.
@MainActor
final class ContinuousFrames {
    private let local: LocalLlamaProvider
    private let camera: CameraService
    private let llmMode: () -> LLMMode
    private let speechBusy: () -> Bool

    private(set) var window = FrameWindow()
    private(set) var stats = FrameStats()
    /// What the last turn carried (`frame_stats`).
    private(set) var lastTurn: (frames: Int, tokens: Int)?
    private(set) var active = false
    private(set) var intervalMs = 0

    private var pending: VisionImage?
    private var loop: Task<Void, Never>?
    private var transition: Task<Void, Never>?
    private var generation = 0
    private var lastReplyEnd: TimeInterval = 0
    /// Set when a turn took its frames, until its generation starts: the encoder stays out of the way of the prefill.
    private var holdUntil: TimeInterval = 0
    private var cancellables = Set<AnyCancellable>()

    init(local: LocalLlamaProvider, camera: CameraService? = nil, llmMode: @escaping () -> LLMMode, speechBusy: @escaping () -> Bool) {
        self.local = local
        self.camera = camera ?? CameraService.shared
        self.llmMode = llmMode
        self.speechBusy = speechBusy
    }

    /// Follows Settings > Camera (mode, interval).
    func follow(_ store: SettingsStore) {
        apply(store.camera)
        store.$camera.removeDuplicates().sink { [weak self] in self?.apply($0) }.store(in: &cancellables)
    }

    func apply(_ settings: CameraSettings) {
        let want = settings.mode == .continuous
        guard want != active || (want && settings.intervalMs != intervalMs) else { return }
        let wasActive = active
        active = want
        intervalMs = settings.intervalMs
        generation += 1
        let gen = generation
        pending = nil
        if !want { camera.stopFrames(); window.clear() }
        let interval = settings.intervalMs
        transition = Task { [weak self] in
            guard let self else { return }
            // n_ctx follows the mode (a vision session in continuous mode needs 4096); the reload waits for idle.
            if want != wasActive, self.local.visionPath != nil {
                do { try await self.local.setVisionContinuous(want) } catch { logger.error("[vision] n_ctx switch failed: \(error.localizedDescription)") }
            }
            guard gen == self.generation, want else { return }
            self.camera.onFrame = { [weak self] in self?.received($0) }
            self.camera.startFrames(intervalMs: interval, maxSide: VisionImageSize.frame)
            logger.info("[vision] continuous on intervalMs=\(interval) llm=\(self.llmMode().rawValue)")
        }
        if !want { logger.info("[vision] continuous off") }
    }

    // MARK: Capture

    private func received(_ image: VisionImage) {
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
        guard local.isVisionLoaded, !local.isGenerating, !speechBusy() else { return false }
        if holdUntil > 0 {
            if ProcessInfo.processInfo.systemUptime < holdUntil { return false }
            holdUntil = 0
        }
        return true
    }

    private func encodeLoop() async {
        while pending != nil, !Task.isCancelled {
            guard canEncode else { try? await Task.sleep(for: .milliseconds(SpeechPriority.pollMs)); continue }
            guard let image = pending, let vision = local.vision else { pending = nil; continue }
            pending = nil
            let before = vision.encodeCount
            do {
                _ = try await vision.encode(image)
                if vision.encodeCount > before { stats.encoded(ms: vision.lastEncodeMs); measuredTokens = vision.lastEncodeTokens } else { stats.encoded(ms: 0) }
                window.markEncoded(image.id)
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
        let frames = window.select(since: lastReplyEnd, tokensPerFrame: tpf)
        lastTurn = (frames.count, frames.count * tpf)
        logger.info("[vision] turn frames=\(frames.count) tokens=\(frames.count * tpf)")
        if !frames.isEmpty { holdUntil = ProcessInfo.processInfo.systemUptime + 3 }
        return frames
    }

    /// The reply of the current turn ended (or was cut): the next turn's frames start here.
    func replyEnded() { lastReplyEnd = ProcessInfo.processInfo.systemUptime }
}
