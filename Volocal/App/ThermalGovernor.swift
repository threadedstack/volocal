import Foundation
import Combine
import os
import UIKit

private let logger = VLog.logger("thermal")

/// Thermal levels the governor reasons about (mirrors `ProcessInfo.ThermalState`, plus ordering and labels).
enum ThermalLevel: Int, Comparable, CaseIterable, Sendable {
    case nominal, fair, serious, critical

    init(_ s: ProcessInfo.ThermalState) {
        switch s {
        case .nominal: self = .nominal
        case .fair: self = .fair
        case .serious: self = .serious
        case .critical: self = .critical
        @unknown default: self = .critical
        }
    }

    static func < (a: ThermalLevel, b: ThermalLevel) -> Bool { a.rawValue < b.rawValue }

    var label: String {
        switch self {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        }
    }

    init?(label: String) {
        guard let l = Self.allCases.first(where: { $0.label == label.lowercased() }) else { return nil }
        self = l
    }
}

/// How busy the face is: idle and sleepy phases draw slower even when the device is cool (plan F04/R1).
enum FaceActivity: String, CaseIterable, Sendable {
    case active, idle, sleepy
}

enum GlowQuality: String, Sendable { case full, simplified, off }

/// Everything the app changes for one thermal level (R3-8). Pure data: the table below is the unit-tested contract.
/// n_ctx is deliberately NOT a lever: a context reload costs seconds, a memory spike and GPU work (R3-8).
struct ThermalPolicy: Equatable, Sendable {
    let level: ThermalLevel
    /// Face Canvas frame rate cap (TimelineView minimumInterval = 1 / fps).
    let faceFPS: Int
    let glow: GlowQuality
    /// Upper bound for the reply length (`SamplingParams.maxTokens`); nil = unchanged.
    let maxTokensCap: Int?
    /// LLM generation/batch threads; nil = the load-time counts.
    let llmThreads: Int?
    /// TTS only starts once the LLM has finished the reply (no GPU/CPU overlap).
    let serializeTTSAndLLM: Bool
    /// Minimum quiet time between the end of one turn and the start of the next generation.
    let interTurnCooldownMs: Int
    /// Energy-VAD gate in front of the STT (Parakeet runs only after the gate opens).
    let vadGateSTT: Bool
    /// Screen brightness ceiling while the face is idle/sleepy; nil = untouched.
    let dimBrightness: Double?
    /// Show the status chip / thermometer glyph.
    let showGlyph: Bool

    /// Frame rate for a face activity: the activity rate (60 active, 24 idle, 15 sleepy) capped by the level.
    func faceFPS(for activity: FaceActivity) -> Int {
        switch activity {
        case .active: return faceFPS
        case .idle: return min(faceFPS, 24)
        case .sleepy: return min(faceFPS, 15)
        }
    }

    func faceInterval(for activity: FaceActivity) -> TimeInterval { 1.0 / Double(faceFPS(for: activity)) }

    static func policy(for level: ThermalLevel) -> ThermalPolicy {
        switch level {
        case .nominal:
            return ThermalPolicy(level: .nominal, faceFPS: 60, glow: .full, maxTokensCap: nil, llmThreads: nil,
                                 serializeTTSAndLLM: false, interTurnCooldownMs: 0, vadGateSTT: false,
                                 dimBrightness: nil, showGlyph: false)
        case .fair:
            return ThermalPolicy(level: .fair, faceFPS: 30, glow: .simplified, maxTokensCap: nil, llmThreads: nil,
                                 serializeTTSAndLLM: false, interTurnCooldownMs: 0, vadGateSTT: false,
                                 dimBrightness: nil, showGlyph: false)
        case .serious:
            return ThermalPolicy(level: .serious, faceFPS: 20, glow: .simplified, maxTokensCap: 96, llmThreads: 1,
                                 serializeTTSAndLLM: true, interTurnCooldownMs: 1500, vadGateSTT: true,
                                 dimBrightness: 0.35, showGlyph: true)
        case .critical:
            return ThermalPolicy(level: .critical, faceFPS: 15, glow: .off, maxTokensCap: 48, llmThreads: 1,
                                 serializeTTSAndLLM: true, interTurnCooldownMs: 4000, vadGateSTT: true,
                                 dimBrightness: 0.2, showGlyph: true)
        }
    }

    var json: [String: Any] {
        ["state": level.label, "faceFPS": faceFPS, "faceFPSIdle": faceFPS(for: .idle), "faceFPSSleepy": faceFPS(for: .sleepy),
         "glow": glow.rawValue, "maxTokensCap": maxTokensCap ?? NSNull(), "llmThreads": llmThreads ?? NSNull(),
         "serializeTTSAndLLM": serializeTTSAndLLM, "interTurnCooldownMs": interTurnCooldownMs, "vadGateSTT": vadGateSTT,
         "dimBrightness": dimBrightness ?? NSNull(), "showGlyph": showGlyph, "nctxChanged": false]
    }
}

/// Screen brightness access (UIScreen in the app, a fake in tests).
protocol BrightnessControl: AnyObject {
    var brightness: Double { get set }
}

final class SystemBrightness: BrightnessControl {
    private var screen: UIScreen {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.screen ?? UIScreen.main
    }
    var brightness: Double {
        get { Double(screen.brightness) }
        set { screen.brightness = CGFloat(newValue) }
    }
}

/// No-op screen (hosted unit tests must never touch the real display).
final class NullBrightness: BrightnessControl { var brightness: Double = 0.5 }

/// Dims to a ceiling and restores the user's own brightness afterwards. Remembers the value from before the
/// first dim, never dims below an already darker setting, and restores exactly once. The pre-dim value is also
/// persisted, so a process that dies while dimmed (crash, kill, reinstall) puts the brightness back on the next launch.
final class BrightnessDimmer {
    static let savedKey = "thermal.savedBrightness"
    private let screen: BrightnessControl
    private let defaults: UserDefaults?
    private(set) var saved: Double?

    init(screen: BrightnessControl, defaults: UserDefaults? = nil) {
        self.screen = screen
        self.defaults = defaults
    }

    var isDimmed: Bool { saved != nil }
    /// The live screen brightness (DEBUG proof of dim / stale recovery on the device).
    var current: Double { screen.brightness }
    func setCurrent(_ v: Double) { screen.brightness = v }

    /// Restores a brightness left behind by a previous process that was dimmed when it died. Returns the value restored.
    @discardableResult
    func recoverStale() -> Double? {
        guard saved == nil, let v = defaults?.object(forKey: Self.savedKey) as? Double else { return nil }
        screen.brightness = v
        // Launch-time writes can be lost: the UIWindowScene (and so its screen) may not be connected yet, and the
        // display may still be applying the previous value. The key stays until `confirmStale` reads the value back.
        pendingStale = v
        return v
    }

    /// A stale value written at launch but not yet read back from the display.
    private(set) var pendingStale: Double?

    /// Re-applies the pending stale brightness and clears it only once the screen reads back the value.
    /// Returns true when nothing is pending any more.
    @discardableResult
    func confirmStale() -> Bool {
        guard let v = pendingStale else { return true }
        if abs(screen.brightness - v) <= 0.02 {
            pendingStale = nil
            defaults?.removeObject(forKey: Self.savedKey)
            return true
        }
        screen.brightness = v
        return false
    }

    func dim(to ceiling: Double) {
        if let v = pendingStale {   // dimming before the stale value settled: the user's value is the stale one
            pendingStale = nil
            screen.brightness = v
        }
        if saved == nil {
            saved = screen.brightness
            defaults?.set(saved, forKey: Self.savedKey)
        }
        guard let saved else { return }
        let target = min(saved, ceiling)
        if abs(screen.brightness - target) > 0.001 { screen.brightness = target }
    }

    func restore() {
        guard let saved else { return }
        screen.brightness = saved
        self.saved = nil
        defaults?.removeObject(forKey: Self.savedKey)
    }
}

/// Observes the system thermal state and publishes the policy every subsystem reads (X04, R3-8).
/// DEBUG `set_thermal` forces a level for tests; the real notification keeps updating `systemLevel` meanwhile.
@MainActor
final class ThermalGovernor: ObservableObject {
    static let shared = ThermalGovernor()

    struct Transition: Equatable {
        let state: String
        let source: String
        let atMs: Double
        let fps: Int
    }

    @Published private(set) var level: ThermalLevel = .nominal
    @Published private(set) var policy: ThermalPolicy = .policy(for: .nominal)
    private(set) var systemLevel: ThermalLevel = .nominal
    private(set) var forcedLevel: ThermalLevel?
    private(set) var enabled = true
    private(set) var transitions: [Transition] = []
    /// Cap on `transitions` (a long soak records the last N).
    static let maxTransitions = 500

    /// Current n_ctx for the `[thermal] ... nctx=` log (never changed by the governor).
    var nctxProvider: () -> Int = { 0 }

    /// True while the face is idle/sleepy (set by the pipeline): dimming applies only then.
    var faceIdle = false { didSet { if oldValue != faceIdle { applyDimming(); objectWillChange.send() } } }
    /// True while the face is in the sleepy phase (15 fps ceiling).
    var faceSleepy = false { didSet { if oldValue != faceSleepy { objectWillChange.send() } } }

    /// Thread-safe mirror of "VAD gate wanted" for the STT task (off the main actor).
    nonisolated let vadGateFlag = AtomicFlag()
    /// Thread-safe mirror of `SharedAudioEngine.aecActive` for the STT task (the VAD gate needs the echo canceller).
    nonisolated let aecActiveFlag = AtomicFlag()
    /// DEBUG/X02: gate the STT even when the device is cool (nil = follow the policy).
    private(set) var vadGateForced: Bool?

    private let processInfo: ProcessInfo
    private let dimmer: BrightnessDimmer
    private var observers: [NSObjectProtocol] = []
    /// The brightness a dead previous process left dimmed, restored by this launch (nil = nothing stale).
    private(set) var staleRecovered: Double?

    /// DEBUG: sets the user's own brightness (only while not dimmed).
    func setUserBrightness(_ v: Double) { if !dimmer.isDimmed { dimmer.setCurrent(v) } }

    init(processInfo: ProcessInfo = .processInfo, screen: BrightnessControl? = nil, observe: Bool = true, initialSystemLevel: ThermalLevel? = nil) {
        self.processInfo = processInfo
        self.dimmer = BrightnessDimmer(screen: screen ?? Self.defaultScreen(), defaults: screen == nil ? .standard : nil)
        systemLevel = initialSystemLevel ?? Self.hostLevel(processInfo)
        if let v = dimmer.recoverStale() {
            staleRecovered = v
            logger.info("[thermal] brightness recovered_stale=\(v)")
            startStaleConfirmation()
        }
        guard observe else { recompute(source: "init"); return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemChanged() }
        })
        // The brightness the user chose is restored when the app leaves the foreground or exits.
        for name in [UIApplication.willResignActiveNotification, UIApplication.willTerminateNotification, UIApplication.didEnterBackgroundNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dimmer.restore() }
            })
        }
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.confirmStaleNow()
                self?.applyDimming()
            }
        })
        recompute(source: "init")
    }

    private var staleTask: Task<Void, Never>?

    /// Polls the display every 250 ms (up to ~15 s) re-applying the stale brightness until it reads back.
    private func startStaleConfirmation() {
        staleTask = Task { @MainActor [weak self] in
            for _ in 0..<60 {
                if Task.isCancelled { return }
                if self?.confirmStaleNow() ?? true { return }
                try? await Task.sleep(for: .milliseconds(250))
            }
            logger.warning("[thermal] brightness stale value never settled")
        }
    }

    @discardableResult
    private func confirmStaleNow() -> Bool {
        let done = dimmer.confirmStale()
        if done, staleTask != nil { logger.info("[thermal] brightness stale settled=\(dimmer.current)"); staleTask = nil }
        return done
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    /// The system level, except in the unit-test host: tests that build a pipeline must not depend on how hot the
    /// phone is, so the host is pinned to nominal (a test forces a level itself via `force`/`setSystemLevel`).
    private static func hostLevel(_ p: ProcessInfo) -> ThermalLevel {
        #if DEBUG
        if Harness.isTestHost { return .nominal }
        #endif
        return ThermalLevel(p.thermalState)
    }

    private static func defaultScreen() -> BrightnessControl {
        #if DEBUG
        if Harness.isTestHost { return NullBrightness() }
        #endif
        return SystemBrightness()
    }

    // MARK: - Inputs

    func systemChanged() {
        systemLevel = Self.hostLevel(processInfo)
        recompute(source: forcedLevel == nil ? "system" : "system-ignored")
    }

    /// Feeds a system state directly (unit tests; the notification path calls `systemChanged`).
    func setSystemLevel(_ l: ThermalLevel) {
        systemLevel = l
        recompute(source: forcedLevel == nil ? "system" : "system-ignored")
    }

    /// DEBUG/test override; nil returns to the real system state.
    func force(_ l: ThermalLevel?) {
        forcedLevel = l
        recompute(source: l == nil ? "cleared" : "forced")
    }

    /// Governor off = every lever released (nominal policy) while the real state is still tracked and reported.
    func setEnabled(_ on: Bool) {
        enabled = on
        recompute(source: on ? "enabled" : "disabled")
    }

    func forceVADGate(_ on: Bool?) {
        vadGateForced = on
        publishGate()
        logger.info("[thermal] vad_gate forced=\(on.map { String($0) } ?? "policy") active=\(vadGateActive)")
    }

    // MARK: - Outputs

    var effectiveLevel: ThermalLevel { enabled ? (forcedLevel ?? systemLevel) : .nominal }
    var vadGateActive: Bool { vadGateForced ?? policy.vadGateSTT }

    /// The sampling in force for the next turn: the user's settings with the thermal reply cap applied.
    func limited(_ p: SamplingParams) -> SamplingParams {
        guard let cap = policy.maxTokensCap, p.maxTokens > cap else { return p }
        var q = p
        q.maxTokens = cap
        return q
    }

    /// Remaining quiet time before a new generation may start, given when the previous turn ended.
    func cooldownRemainingMs(sinceTurnEndMs elapsed: Double?) -> Int {
        guard let elapsed else { return 0 }
        return max(0, policy.interTurnCooldownMs - Int(elapsed))
    }

    func faceInterval(_ a: FaceActivity) -> TimeInterval { policy.faceInterval(for: a) }

    var json: [String: Any] {
        var p = policy.json
        p["systemState"] = systemLevel.label
        p["forced"] = forcedLevel?.label ?? NSNull()
        p["enabled"] = enabled
        p["vadGateActive"] = vadGateActive
        p["brightnessDimmed"] = dimmer.isDimmed
        p["screenBrightness"] = dimmer.current
        p["staleRecovered"] = staleRecovered ?? NSNull()
        p["brightnessSaved"] = dimmer.saved ?? NSNull()
        p["faceIdle"] = faceIdle
        p["nctx"] = nctxProvider()
        p["transitions"] = transitions.map { ["state": $0.state, "source": $0.source, "atMs": $0.atMs, "fps": $0.fps] as [String: Any] }
        return p
    }

    // MARK: - Private

    private func recompute(source: String) {
        let new = effectiveLevel
        let changed = new != level || transitions.isEmpty
        level = new
        policy = .policy(for: new)
        publishGate()
        applyDimming()
        guard changed else { return }
        let t = Transition(state: new.label, source: source, atMs: FileLogSink.monotonicMs(), fps: policy.faceFPS)
        transitions.append(t)
        if transitions.count > Self.maxTransitions { transitions.removeFirst(transitions.count - Self.maxTransitions) }
        logger.info("[thermal] state=\(new.label) fps=\(policy.faceFPS) nctx=\(nctxProvider()) src=\(source) system=\(systemLevel.label) maxTokens=\(policy.maxTokensCap.map(String.init) ?? "-") threads=\(policy.llmThreads.map(String.init) ?? "-") serial=\(policy.serializeTTSAndLLM) cooldown_ms=\(policy.interTurnCooldownMs) vad=\(policy.vadGateSTT) dim=\(policy.dimBrightness.map { String($0) } ?? "-")")
    }

    private func publishGate() { vadGateFlag.set(vadGateActive) }

    private func applyDimming() {
        if let ceiling = policy.dimBrightness, faceIdle {
            let wasDimmed = dimmer.isDimmed
            dimmer.dim(to: ceiling)
            if !wasDimmed { logger.info("[thermal] brightness dim=\(ceiling) saved=\(dimmer.saved ?? -1)") }
        } else if dimmer.isDimmed {
            let saved = dimmer.saved ?? -1
            dimmer.restore()
            logger.info("[thermal] brightness restored=\(saved)")
        }
    }
}

/// Lock-protected boolean readable from any thread.
final class AtomicFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    func set(_ v: Bool) { lock.withLock { $0 = v } }
    var value: Bool { lock.withLock { $0 } }
}
