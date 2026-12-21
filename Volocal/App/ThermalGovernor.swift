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
                                 serializeTTSAndLLM: false, interTurnCooldownMs: 0, vadGateSTT: false, showGlyph: false)
        case .fair:
            return ThermalPolicy(level: .fair, faceFPS: 30, glow: .simplified, maxTokensCap: nil, llmThreads: nil,
                                 serializeTTSAndLLM: false, interTurnCooldownMs: 0, vadGateSTT: false, showGlyph: false)
        case .serious:
            return ThermalPolicy(level: .serious, faceFPS: 20, glow: .simplified, maxTokensCap: 96, llmThreads: 1,
                                 serializeTTSAndLLM: true, interTurnCooldownMs: 1500, vadGateSTT: true, showGlyph: true)
        case .critical:
            return ThermalPolicy(level: .critical, faceFPS: 15, glow: .off, maxTokensCap: 48, llmThreads: 1,
                                 serializeTTSAndLLM: true, interTurnCooldownMs: 4000, vadGateSTT: true, showGlyph: true)
        }
    }

    var json: [String: Any] {
        ["state": level.label, "faceFPS": faceFPS, "faceFPSIdle": faceFPS(for: .idle), "faceFPSSleepy": faceFPS(for: .sleepy),
         "glow": glow.rawValue, "maxTokensCap": maxTokensCap ?? NSNull(), "llmThreads": llmThreads ?? NSNull(),
         "serializeTTSAndLLM": serializeTTSAndLLM, "interTurnCooldownMs": interTurnCooldownMs, "vadGateSTT": vadGateSTT,
         "showGlyph": showGlyph, "nctxChanged": false]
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

    /// True while the face is idle/sleepy (set by the pipeline).
    var faceIdle = false { didSet { if oldValue != faceIdle { objectWillChange.send() } } }
    /// True while the face is in the sleepy phase (15 fps ceiling).
    var faceSleepy = false { didSet { if oldValue != faceSleepy { objectWillChange.send() } } }

    /// Thread-safe mirror of "VAD gate wanted" for the STT task (off the main actor).
    nonisolated let vadGateFlag = AtomicFlag()
    /// Thread-safe mirror of `SharedAudioEngine.aecActive` for the STT task (the VAD gate needs the echo canceller).
    nonisolated let aecActiveFlag = AtomicFlag()
    /// DEBUG/X02: gate the STT even when the device is cool (nil = follow the policy).
    private(set) var vadGateForced: Bool?

    private let processInfo: ProcessInfo
    private var observers: [NSObjectProtocol] = []
    init(processInfo: ProcessInfo = .processInfo, observe: Bool = true, initialSystemLevel: ThermalLevel? = nil) {
        self.processInfo = processInfo
        systemLevel = initialSystemLevel ?? Self.hostLevel(processInfo)
        // One-time cleanup of a key an earlier build persisted; never touches the screen.
        UserDefaults.standard.removeObject(forKey: "thermal.savedBrightness")
        guard observe else { recompute(source: "init"); return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemChanged() }
        })
        recompute(source: "init")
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
        guard changed else { return }
        let t = Transition(state: new.label, source: source, atMs: FileLogSink.monotonicMs(), fps: policy.faceFPS)
        transitions.append(t)
        if transitions.count > Self.maxTransitions { transitions.removeFirst(transitions.count - Self.maxTransitions) }
        logger.info("[thermal] state=\(new.label) fps=\(policy.faceFPS) nctx=\(nctxProvider()) src=\(source) system=\(systemLevel.label) maxTokens=\(policy.maxTokensCap.map(String.init) ?? "-") threads=\(policy.llmThreads.map(String.init) ?? "-") serial=\(policy.serializeTTSAndLLM) cooldown_ms=\(policy.interTurnCooldownMs) vad=\(policy.vadGateSTT)")
    }

    private func publishGate() { vadGateFlag.set(vadGateActive) }
}

/// Lock-protected boolean readable from any thread.
final class AtomicFlag: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    func set(_ v: Bool) { lock.withLock { $0 = v } }
    var value: Bool { lock.withLock { $0 } }
}
