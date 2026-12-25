import Combine
import Foundation
import UIKit

private let logger = VLog.logger("vision")

/// What the continuous-frame loop needs from the local model (a fake in tests).
@MainActor
protocol FrameEncoder: AnyObject {
    var isVisionLoaded: Bool { get }
    /// The app is resigning active / backgrounded: no GPU work.
    var isInactive: Bool { get }
    var visionPath: String? { get }
    /// Re-attaches the projector when a memory warning freed it (it is remembered); true when it is loaded.
    func ensureVisionLoaded() async -> Bool
    /// n_ctx of the loaded model (the frames of a turn are limited to what it holds).
    var contextTokens: Int { get }
    /// Encodes `image`; `ms` is the encoder's own time (0 when it was already encoded), `tokens` the image's tokens either way.
    func encodeFrame(_ image: VisionImage) async throws -> (ms: Double, tokens: Int)
}

extension LocalLlamaProvider: FrameEncoder {
    func ensureVisionLoaded() async -> Bool { await ensureVision() }
    func encodeFrame(_ image: VisionImage) async throws -> (ms: Double, tokens: Int) {
        guard let v = vision else { throw VisionError.notLoaded }
        let before = v.encodeCount
        let e = try await v.encode(image)
        return (v.encodeCount > before ? v.lastEncodeMs : 0, e.nTokens)
    }
}

/// Continuous camera mode (spec 4H "Continuous", V05). While `camera.mode == .continuous` the camera delivers a 256 px frame
/// every `intervalMs`. Frames go into the 10 s `FrameWindow`; on the local paths each is also run through the vision
/// encoder as it arrives (on its own thread, never behind a decode on the `LlamaContext` actor), and the model state is rolled
/// forward frame by frame (`nextRoll`). The encoder stays out while a reply is under way or speech needs the SoC
/// (`SpeechPriority.llmShouldYield`); while it waits the newest frame replaces the pending one and the older one counts as dropped. In `remoteOnly` nothing is
/// encoded on the phone. Remote paths get each frame's JPEG made at capture, so a request is not delayed by it.
@MainActor
final class ContinuousFrames {
    private let local: FrameEncoder
    private let camera: CameraService
    private let llmMode: () -> LLMMode
    private let speechBusy: () -> Bool
    /// The model is decoding (a reply, a hedge prefill or a roll step): frames are still captured (newest wins, drops counted), none is encoded.
    private let decodeBusy: () -> Bool

    private(set) var window = FrameWindow()
    private(set) var stats = FrameStats()
    /// What the last turn carried (`frame_stats`).
    private(set) var lastTurn: (frames: Int, tokens: Int)?
    private(set) var active = false
    /// An encode is running on the GPU: a roll step (decode) does not start meanwhile.
    private(set) var isEncoding = false
    private(set) var intervalMs = 0

    private var pending: VisionImage?
    /// The newest captured frame, not yet converted: only the frame the encoder picks up is ever converted (newest wins).
    private var pendingFrame: CapturedFrame?
    private var remoteConverting = false
    /// Bumped whenever the frames in flight stop belonging to the current scene (camera, mode or interval changed; the app left the foreground).
    private var sceneEpoch = 0
    private var loop: Task<Void, Never>?
    private var transition: Task<Void, Never>?
    private var foreground = true
    private var position: CameraPosition?
    /// `ready`: the current switch of the mode finished (frames flow).
    private var ready = false
    private var generation = 0
    private var lastReplyEnd: TimeInterval = 0
    private var lastTakeAt: TimeInterval = 0
    /// Where the open turn's frames start (the previous reply's end when its first take happened).
    private var turnSince: TimeInterval = 0
    /// A take happened and its reply has not completed.
    private var turnOpen = false
    private var cancellables = Set<AnyCancellable>()

    init(local: FrameEncoder, camera: CameraService? = nil, llmMode: @escaping () -> LLMMode, speechBusy: @escaping () -> Bool, decodeBusy: @escaping () -> Bool = { false }) {
        self.local = local
        self.camera = camera ?? CameraService.shared
        self.llmMode = llmMode
        self.speechBusy = speechBusy
        self.decodeBusy = decodeBusy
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
            window.clear(); pending = nil; pendingFrame = nil; sceneEpoch += 1
        }
        let want = settings.mode == .continuous
        guard want != active || (want && settings.intervalMs != intervalMs) else { return }
        active = want
        ready = false
        intervalMs = settings.intervalMs
        generation += 1
        sceneEpoch += 1
        let gen = generation
        pending = nil; pendingFrame = nil
        if !want { camera.stopFrames(); window.clear() }
        let interval = settings.intervalMs
        // Transitions run one at a time: the previous one (a model reload may be in flight) is cancelled and awaited first.
        let previous = transition
        previous?.cancel()
        transition = Task { [weak self] in
            await previous?.value
            guard let self, gen == self.generation else { return }
            guard gen == self.generation, want else { return }
            self.ready = true
            self.camera.onFrame = { [weak self] in self?.receivedFrame($0) }
            self.camera.wantsFrame = { [weak self] in !(self?.speechBusy() ?? false) }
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
        if on { if ready || transition == nil { startDelivery() } } else { camera.stopFrames(); pending = nil; pendingFrame = nil; sceneEpoch += 1 }
    }

    private func observeScene() {
        let nc = NotificationCenter.default
        nc.publisher(for: UIApplication.didEnterBackgroundNotification).sink { [weak self] _ in self?.setForeground(false) }.store(in: &cancellables)
        nc.publisher(for: UIApplication.willEnterForegroundNotification).sink { [weak self] _ in self?.setForeground(true) }.store(in: &cancellables)
    }

    // MARK: Capture

    /// The camera's newest frame, still unconverted. On the local paths it waits as the single pending frame (a newer one replaces it
    /// and counts as dropped) and is converted when the encoder takes it. `remoteOnly` has no encoder: its frames are converted
    /// at once, for the window and their JPEGs.
    func receivedFrame(_ frame: CapturedFrame) {
        guard active else { return }
        if llmMode() == .remoteOnly {
            // One conversion at a time (each holds a sensor buffer): a frame arriving meanwhile is dropped, the newest wins.
            guard !remoteConverting else { stats.captured(); stats.dropped(); return }
            remoteConverting = true
            let gen = sceneEpoch
            Task {
                let image = await frame.convert()
                remoteConverting = false
                if let image, gen == sceneEpoch { received(image) }
            }
            return
        }
        stats.captured()
        if pendingFrame != nil || pending != nil { stats.dropped() }
        pending = nil
        pendingFrame = frame
        kick()
    }

    /// A converted frame (remote-only delivery; tests).
    func received(_ image: VisionImage) {
        guard active else { return }
        stats.captured()
        admit(image)
        guard llmMode() != .remoteOnly else { return }
        if pending != nil || pendingFrame != nil { stats.dropped() }
        pendingFrame = nil
        pending = image
        kick()
    }

    /// The frame enters the 10 s window (and gets its JPEG ready when a remote path may use it).
    private func admit(_ image: VisionImage) {
        window.add(image, now: clock())
        if llmMode() != .localOnly {
            Task.detached(priority: .utility) { _ = image.jpegData() }
        }
    }

    private func kick() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            await self?.encodeLoop()
            self?.loop = nil
        }
    }

    private var canEncode: Bool {
        guard foreground, local.isVisionLoaded || local.visionPath != nil, !local.isInactive, !speechBusy(), !decodeBusy() else { return false }
        return true
    }

    private func encodeLoop() async {
        while pending != nil || pendingFrame != nil, !Task.isCancelled {
            // Speech has the SoC: a frame waiting for it is dropped (the next one is captured fresh), not encoded after the speech.
            if speechBusy() {
                if pending != nil || pendingFrame != nil { stats.dropped() }
                pending = nil; pendingFrame = nil
                break
            }
            guard canEncode else { try? await Task.sleep(for: .milliseconds(SpeechPriority.pollMs)); continue }
            isEncoding = true   // the conversion of the frame it takes is part of the encoder's work
            // A memory warning frees the projector; the encoder needs it back before it takes a frame.
            if !local.isVisionLoaded, !(await local.ensureVisionLoaded()) {
                isEncoding = false
                if pending != nil || pendingFrame != nil { stats.failed() }
                pending = nil; pendingFrame = nil
                continue
            }
            var taken = pending
            pending = nil
            if taken == nil, let frame = pendingFrame {
                pendingFrame = nil
                let gen = sceneEpoch
                taken = await frame.convert()
                // The camera, the mode or the app's state changed during the conversion: the frame belongs to the old scene.
                if gen != sceneEpoch || !active || !foreground { taken = nil }
                if let t = taken { admit(t) }
            }
            guard let image = taken else { isEncoding = false; continue }
            do {
                let r: (ms: Double, tokens: Int)
                do { r = try await local.encodeFrame(image); isEncoding = false } catch { isEncoding = false; throw error }
                stats.encoded(ms: r.ms)
                if r.tokens > 0 { measuredTokens = r.tokens }
                window.markEncoded(image.id)
                onFrameEncoded?()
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
    /// budget is never spent twice.
    func takeTurnFrames(merging: Bool = false, rollKey key: Int? = nil) -> [VisionImage] {
        guard active else { return [] }
        if llmMode() != .remoteOnly, !local.isVisionLoaded, local.visionPath == nil { return [] }
        let now = clock()
        let since = merging && turnOpen ? turnSince : max(lastReplyEnd, merging ? 0 : lastTakeAt)
        let tpf = tokensPerFrame
        // A remote-only turn is not bounded by the local context (frames are not decoded on the phone).
        let budget = llmMode() == .remoteOnly ? FrameWindow.imageBudget : FrameWindow.budget(contextTokens: local.contextTokens)
        var frames = window.select(since: since, now: now, tokensPerFrame: tpf, budget: budget, encodedOnly: llmMode() != .remoteOnly)
        pinMode = .fresh
        // The frames decoded while the user spoke (the rolling state) ride on the turn as they are, with only the newest frame
        // added: that one frame and the words are all the turn still decodes.
        if !merging, let key, key == rollKey, let last = rolled.last,
           rolled.count <= max(1, min(FrameWindow.maxFramesPerTurn, budget / max(1, tpf))) {
            frames = rolled
            pinMode = .same
            if let n = window.images.last, n.id != last.id, n.capturedAt > last.capturedAt, frames.count < FrameWindow.maxFramesPerTurn {
                frames.append(n); pinMode = .newestSwapped
            }
        }
        lastPinMode = pinMode
        if !(merging && turnOpen) { turnSince = since }
        lastTurn = (frames.count, frames.count * tpf)
        turnOpen = true
        lastTakeAt = now
        logger.info("[vision] turn frames=\(frames.count) tokens=\(frames.count * tpf) merging=\(merging) pin=\(pinMode.rawValue) rolled=\(rolled.count) keyMatch=\(key.map { $0 == rollKey } ?? false) rolledAge=\(rolled.first.map { Int(now - $0.capturedAt) } ?? -1)")
        return frames
    }

    /// The clock turns and the rolling state are timed by (tests move it).
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    enum PinMode: String { case fresh, same, newestSwapped }
    private var pinMode = PinMode.fresh
    /// How the last turn's frames related to the rolling state: `same` = exactly its frames, `newestSwapped` = its frames and
    /// the newest one, `fresh` = chosen on their own.
    private(set) var lastPinMode = PinMode.fresh

    // MARK: Rolling decoded state

    /// Called after each frame is encoded (the pipeline decodes it into the rolling state when the model is free).
    var onFrameEncoded: (() -> Void)?
    /// The frames the model's state already holds, in order (their checkpoint is the last one decoded). Only the pipeline's
    /// completed steps add to it (`commitRoll`).
    private(set) var rolled: [VisionImage] = []
    private var rollKey = 0
    /// When the step in flight started, and what the last finished step took per frame it decoded.
    private var rollStartedAt: TimeInterval = 0
    private var rollSecondsPerFrame = 0.0

    /// The next frame to decode into the rolling state, with the frames already in it: the newest encoded frame after the last
    /// one rolled. `key` identifies what the state was built on (history, persona, attached images): another key starts it
    /// over. A state holds at most one frame fewer than a turn carries (the turn adds its own newest). When its oldest frame has
    /// left the 10 s window the state is rebuilt (`restart`) from the next frame and the frames it keeps: its own of the window's
    /// newer half (`FrameWindow.rebuildKeepSeconds`), as many of the most recent as decode, with the next frame and at the last
    /// step's pace, before the second frame after the next one arrives. The first of those two waits for the encoder, so that
    /// the encoder is back before the second. The old state stays in use until that replacement has been decoded, so a turn that
    /// arrives meanwhile still reuses it. nil when there is nothing to add.
    func nextRoll(key: Int) -> (rolled: [VisionImage], next: VisionImage, restart: Bool)? {
        guard active, !turnOpen else { return nil }
        if key != rollKey { rolled = []; rollKey = key }
        let now = clock()
        let restart = rolled.first.map { $0.capturedAt < now - FrameWindow.windowSeconds } ?? false
        let budget = llmMode() == .remoteOnly ? FrameWindow.imageBudget : FrameWindow.budget(contextTokens: local.contextTokens)
        let capacity = min(FrameWindow.maxFramesPerTurn, max(1, budget / max(1, tokensPerFrame))) - 1
        let since = max(lastReplyEnd, lastTakeAt, now - FrameWindow.windowSeconds)
        let after = rolled.last?.capturedAt ?? -.infinity
        guard let next = window.entries.last(where: { $0.encoded && $0.image.capturedAt >= since && $0.image.capturedAt > after })?.image else { return nil }
        var base = rolled
        if restart {
            let recent = rolled.filter { $0.capturedAt >= now - FrameWindow.rebuildKeepSeconds }
            let untilSecondArrival = next.capturedAt + 2 * Double(intervalMs) / 1000 - now
            let fit = rollSecondsPerFrame > 0 && intervalMs > 0 ? Int(untilSecondArrival / rollSecondsPerFrame) : recent.count + 1
            base = Array(recent.suffix(max(0, fit - 1)))
        }
        guard base.count < capacity else { return nil }
        rollStartedAt = now
        return (base, next, restart)
    }

    /// The state now holds `image` too (its decode finished). `rebuiltOn`: the step was a `restart`, and the state holds the
    /// frames it kept and `image`.
    func commitRoll(_ image: VisionImage, key: Int, rebuiltOn kept: [VisionImage]? = nil) {
        guard key == rollKey, !turnOpen, kept != nil || (rolled.last.map { $0.capturedAt < image.capturedAt } ?? true) else { return }
        if let kept { rolled = kept + [image] } else { rolled.append(image) }
        rollSecondsPerFrame = (clock() - rollStartedAt) / Double((kept?.count ?? 0) + 1)
    }

    /// The conversation was cleared: nothing carries over to the next turn.
    func reset() {
        rolled = []
        lastReplyEnd = 0; lastTakeAt = 0; turnSince = 0; turnOpen = false; lastTurn = nil
    }

    /// The reply of the current turn ended (`interrupted`: cut short by the user's next words).
    func replyEnded(interrupted: Bool = false) {
        if interrupted { return }   // the cut turn stays open: its frames were taken at `turnSince`, the next take continues from there
        lastReplyEnd = ProcessInfo.processInfo.systemUptime
        turnOpen = false
    }

    #if DEBUG
    /// Harness: the camera's source changed (another scene): the frames of the old one leave the window.
    func clearWindow() { window.clear(); pending = nil; pendingFrame = nil; sceneEpoch += 1 }
    /// Tests: runs as if Settings > Camera were continuous, without a camera.
    func activateForTests(intervalMs: Int = 0) { active = true; self.intervalMs = intervalMs }
    var encodeLoopIdle: Bool { loop == nil }
    #endif
}
