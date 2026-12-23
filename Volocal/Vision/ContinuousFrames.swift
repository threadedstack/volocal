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
    /// Encodes `image`; `ms` is the encoder's own time (0 when it was already encoded), `tokens` the image's tokens either way.
    func encodeFrame(_ image: VisionImage) async throws -> (ms: Double, tokens: Int)
    func setVisionContinuous(_ on: Bool) async throws
}

extension LocalLlamaProvider: FrameEncoder {
    func encodeFrame(_ image: VisionImage) async throws -> (ms: Double, tokens: Int) {
        guard let v = vision else { throw VisionError.notLoaded }
        let before = v.encodeCount
        let e = try await v.encode(image)
        return (v.encodeCount > before ? v.lastEncodeMs : 0, e.nTokens)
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
    private var position: CameraPosition?
    /// Whether the local context is the larger continuous-mode one, as last switched; `ready`: the current transition finished.
    private var ctxContinuous = false
    private var ready = false
    private var generation = 0
    private var lastReplyEnd: TimeInterval = 0
    private var lastTakeAt: TimeInterval = 0
    /// Where the open turn's frames start (the previous reply's end when its first take happened).
    private var turnSince: TimeInterval = 0
    /// A take happened and its reply has not completed.
    private var turnOpen = false
    /// Set when a turn took its frames, until its generation starts: the encoder stays out of the way of the prefill.
    private var holdUntil: TimeInterval = 0
    private var cancellables = Set<AnyCancellable>()

    init(local: FrameEncoder, camera: CameraService? = nil, llmMode: @escaping () -> LLMMode, speechBusy: @escaping () -> Bool) {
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
        if settings.position != position {
            // Frames of the other camera are another scene: they never ride on a turn.
            position = settings.position
            window.clear(); pending = nil
        }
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
            if want != self.ctxContinuous, self.local.visionPath != nil, self.llmMode() != .remoteOnly {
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
        window.add(image, now: clock())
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

    /// The frames the next user turn carries (continuous mode only): those since the previous reply ended (at most the
    /// last 10 s), within the image budget. `merging`: the user's words continue an interrupted turn whose message has not
    /// been answered; the frames are then re-selected over the whole merged span and replace that message's frames, so the
    /// budget is never spent twice. Marks the encoder to stay out of the way until the turn's generation starts.
    func takeTurnFrames(merging: Bool = false) -> [VisionImage] {
        guard active else { return [] }
        if llmMode() != .remoteOnly, !local.isVisionLoaded, local.visionPath == nil { return [] }
        let now = clock()
        let since = merging && turnOpen ? turnSince : max(lastReplyEnd, merging ? 0 : lastTakeAt)
        defer { pinned = nil }
        let tpf = tokensPerFrame
        // A remote-only turn is not bounded by the local context (frames are not decoded on the phone).
        let budget = llmMode() == .remoteOnly ? FrameWindow.imageBudget : FrameWindow.budget(contextTokens: local.contextTokens)
        var frames = window.select(since: since, now: now, tokensPerFrame: tpf, budget: budget)
        // The frames pre-decoded while the user spoke ride on the turn as they are, when still recent and from the same span.
        pinMode = .fresh
        if !merging, let p = pinned, p.since == since, now - p.at < 12, !p.frames.isEmpty, let newest = frames.last {
            // Frames captured while the user spoke still count (the newest frame is always included): when the selection over the
            // whole span is the pinned one, everything decoded ahead is reused; when only the newest frame is new, the pinned
            // frames before it are kept and just it is decoded (the checkpoint before the last frame). Anything else is fresh.
            if frames.map(\.id) == p.frames.map(\.id) {
                pinMode = .same
            } else if newest.id == p.frames.last?.id {
                frames = p.frames; pinMode = .same
            } else if p.frames.count >= 2 {
                // The pinned frames need not still be in the window: the oldest of them ages out of it (10 s) while the user
                // speaks, but the model state already holds them and their embeddings are cached.
                frames = Array(p.frames.dropLast()) + [newest]; pinMode = .newestSwapped
            }
        }
        lastPinMode = pinMode
        if !(merging && turnOpen) { turnSince = since }
        lastTurn = (frames.count, frames.count * tpf)
        turnOpen = true
        lastTakeAt = now
        logger.info("[vision] turn frames=\(frames.count) tokens=\(frames.count * tpf) merging=\(merging) pin=\(pinMode.rawValue) pinned=\(pinned?.frames.count ?? 0) sameSince=\(pinned.map { $0.since == since } ?? false)")
        if !frames.isEmpty { holdUntil = now + 3 }
        return frames
    }

    /// The frames chosen while the user is still speaking (pre-decode): the turn that follows takes the very same frames, so
    /// the model state decoded for them is reused. nil when none.
    /// The clock turns and pins are timed by (tests move it).
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var pinned: (frames: [VisionImage], since: TimeInterval, at: TimeInterval)?
    enum PinMode: String { case fresh, same, newestSwapped }
    private var pinMode = PinMode.fresh
    /// How the last turn's frames related to the pinned (pre-decoded) set.
    private(set) var lastPinMode = PinMode.fresh
    /// The ids pre-selected for the pre-decode (nil when none pinned).
    var pinnedIDs: [UUID]? { pinned?.frames.map(\.id) }

    /// Selects the frames the next turn will carry and pins them. Does not take them (no hold, no turn record).
    func preselect() -> [VisionImage] {
        guard active, !turnOpen else { return [] }
        if llmMode() != .remoteOnly, !local.isVisionLoaded, local.visionPath == nil { return [] }
        let since = max(lastReplyEnd, lastTakeAt)
        let budget = llmMode() == .remoteOnly ? FrameWindow.imageBudget : FrameWindow.budget(contextTokens: local.contextTokens)
        let frames = window.select(since: since, now: clock(), tokensPerFrame: tokensPerFrame, budget: budget)
        pinned = frames.isEmpty ? nil : (frames, since, clock())
        return frames
    }

    /// The pre-decode will not run: the turn selects its frames on its own.
    func discardPin() { pinned = nil }

    /// The conversation was cleared: nothing carries over to the next turn.
    func reset() {
        pinned = nil
        lastReplyEnd = 0; lastTakeAt = 0; turnSince = 0; turnOpen = false; lastTurn = nil; holdUntil = 0
    }

    /// The reply of the current turn ended (`interrupted`: cut short by the user's next words).
    func replyEnded(interrupted: Bool = false) {
        if interrupted { return }   // the cut turn stays open: its frames were taken at `turnSince`, the next take continues from there
        lastReplyEnd = ProcessInfo.processInfo.systemUptime
        turnOpen = false
    }

    #if DEBUG
    /// Tests: runs as if Settings > Camera were continuous, without a camera.
    func activateForTests() { active = true }
    var encodeLoopIdle: Bool { loop == nil }
    #endif
}
