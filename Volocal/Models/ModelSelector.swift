import Foundation
import Combine

private let logger = VLog.logger("model")

/// The LLM as the selector drives it (`LLMManager` conforms; tests inject a fake). A swap unloads the resident
/// model, settles, then loads: never two weight sets resident.
@MainActor
protocol ModelSwapHost: ActiveModelHost {
    var modelSizeBytes: UInt64 { get }
    func activate(path: String, trusted: Bool) async throws
    /// Puts the model's own persisted context and sampling settings in force before its weights load.
    func prepareLoad(modelID: String)
}

extension LLMManager: ModelSwapHost {
    func activate(path: String, trusted: Bool) async throws { try await swapModel(path: path, trusted: trusted) }

    func prepareLoad(modelID: String) {
        let s = SettingsStore.shared
        local.contextParams = (s.contextParams(forModelID: modelID) ?? ContextInitParams()).normalized()
        if let sp = s.sampling(forModelID: modelID) { local.setSampling(sp, userSet: true) } else { local.resetSamplingToModelDefaults() }
    }
}

/// Resumes a continuation exactly once (first of the work and the timer wins). MainActor-confined.
@MainActor
final class TimeoutGate {
    private var done = false
    func finish(_ body: () -> Void) { guard !done else { return }; done = true; body() }
}

/// What a `select` call ended as.
enum SelectOutcome: Equatable, Sendable {
    case selected(id: String, ms: Int)
    case already(id: String)
    /// A newer `select` took over before this one finished (last one wins).
    case superseded(id: String)
    /// Refused before touching the resident model: `notDownloaded`, `wontFit`, `badModel`, `unknownModel`.
    case rejected(id: String, reason: String)
    /// The load failed; `revertedTo` is the previous model when it was put back.
    case failed(id: String, reason: String, revertedTo: String?)

    var name: String {
        switch self {
        case .selected: return "selected"
        case .already: return "already"
        case .superseded: return "superseded"
        case .rejected: return "rejected"
        case .failed: return "failed"
        }
    }

    var json: [String: Any] {
        switch self {
        case .selected(let id, let ms): return ["ok": true, "outcome": name, "id": id, "ms": ms]
        case .already(let id): return ["ok": true, "outcome": name, "id": id]
        case .superseded(let id): return ["ok": false, "outcome": name, "id": id]
        case .rejected(let id, let r): return ["ok": false, "outcome": name, "id": id, "error": r]
        case .failed(let id, let r, let back): return ["ok": false, "outcome": name, "id": id, "error": "loadFailed", "reason": r, "revertedTo": back ?? NSNull()]
        }
    }
}

/// A model that could not be activated, with what the Retry action re-selects.
struct ModelFailure: Equatable, Sendable {
    var id: String
    var reason: String
}

/// D06: the active LLM. `select(id)` is last-one-wins with a memory gate, `unload -> settle -> load`, a revert to the
/// previous model on failure, the persisted selection (`SettingsStore.activeModelID` / `lastGoodModelID`) and the
/// `[model] ...` logs. The crash-loop `loading <id>` sentinel is written by `LLMManager` around every load.
@MainActor
final class ModelSelector: ObservableObject {
    static let shared = ModelSelector()

    @Published private(set) var loadState: ModelLoadState = .idle
    /// File name of the model the newest `select` is moving to (nil when idle).
    @Published private(set) var pendingID: String?
    /// The last failed activation (cleared by the next successful one). Shown in the drawer with a Retry action.
    @Published private(set) var failure: ModelFailure?
    /// Why the boot or the last switch used a different model than asked (stale sentinel, wontFit, bad model).
    @Published private(set) var notice: String?

    weak var host: ModelSwapHost?
    /// Runs after a successful swap with the new model resident (the app re-fits the persona prompt and sampling to it).
    var onSwapped: (@MainActor () async -> Void)?
    private let settings: () -> SettingsStore
    private let resolve: (String) -> ModelResolution
    private let fit: @MainActor (ModelResolution, UInt64) -> ModelFit
    private var token = 0
    private(set) var selectCount = 0
    private(set) var supersededCount = 0
    private var bag: AnyCancellable?

    init(settings: @escaping () -> SettingsStore = { SettingsStore.shared },
         resolve: @escaping (String) -> ModelResolution = { ModelResolver.resolve($0) },
         fit: @escaping @MainActor (ModelResolution, UInt64) -> ModelFit = { r, resident in ModelFit.classify(r, residentLLMBytes: resident).fit }) {
        self.settings = settings; self.resolve = resolve; self.fit = fit
    }

    /// Mirrors the LLM manager's load state (also covers boot and background reloads, which do not go through `select`).
    func follow(_ llm: LLMManager) {
        host = llm
        loadState = llm.loadState
        bag = llm.$loadState.sink { [weak self] in self?.loadState = $0 }
    }

    /// True while a model is unloading or loading (the face shows its thinking-style state).
    var isSwitching: Bool { loadState.isBusy }

    static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        return (a as NSString).lastPathComponent == (b as NSString).lastPathComponent
    }

    /// Whether a model came with the app/catalog (never permanently marked bad, R3-24) rather than being imported.
    static func isTrusted(_ r: ModelResolution) -> Bool { r.entry != nil }

    @discardableResult
    func select(_ key: String, force: Bool = false) async -> SelectOutcome {
        guard let host else { return .rejected(id: key, reason: "noHost") }
        let r = resolve(key)
        guard let path = r.path else {
            logger.warning("[model] select rejected id=\(key) reason=notDownloaded")
            return .rejected(id: key, reason: "notDownloaded")
        }
        let id = (path as NSString).lastPathComponent
        let trusted = Self.isTrusted(r)
        if !trusted && ModelSentinel.shared.isBad(path) {
            logger.warning("[model] select rejected id=\(id) reason=badModel")
            return .rejected(id: id, reason: "badModel")
        }
        if !force && Self.same(host.activeModelFile, id) && pendingID == nil && host.modelSizeBytes > 0 {
            logger.info("[model] select already id=\(id)")
            return .already(id: id)
        }
        // Memory gate before anything is unloaded: a model that cannot fit next to STT+TTS is never loaded.
        let verdict = fit(r, host.modelSizeBytes)
        if verdict == .wontFit {
            logger.warning("[model] select rejected id=\(id) reason=wontFit")
            return .rejected(id: id, reason: "wontFit")
        }
        token += 1
        let mine = token
        selectCount += 1
        pendingID = id
        let previous = host.activeModelFile
        let previousPath = previous.flatMap { resolve($0).path }
        logger.info("[model] select id=\(id) from=\(previous ?? "none") fit=\(verdict.rawValue) trusted=\(trusted)")
        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            host.prepareLoad(modelID: id)
            try await Self.withTimeout(loadTimeout) { try await host.activate(path: path, trusted: trusted) }
            guard mine == token else { return superseded(id) }
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            pendingID = nil
            failure = nil
            notice = nil
            let s = settings()
            s.activeModelID = id
            if host.modelSizeBytes > 0 { s.lastGoodModelID = id }   // a load skipped in perception mode proved nothing
            logger.info("[model] select done id=\(id) ms=\(ms)")
            await onSwapped?()
            return .selected(id: id, ms: ms)
        } catch is CancellationError {
            return superseded(id)
        } catch {
            guard mine == token else { return superseded(id) }
            let reason = error.localizedDescription
            logger.error("[model] select failed id=\(id): \(reason)")
            var back: String?
            if let previous, let previousPath, !Self.same(previous, id) {
                do {
                    host.prepareLoad(modelID: previous)
                    try await host.activate(path: previousPath, trusted: Self.isTrusted(resolve(previous)))
                    back = previous
                    logger.info("[model] select reverted to=\(previous)")
                } catch { logger.error("[model] revert to \(previous) failed: \(error.localizedDescription)") }
            }
            guard mine == token else { return superseded(id) }
            pendingID = nil
            failure = ModelFailure(id: id, reason: reason)
            notice = "Could not load \(id): \(reason)" + (back.map { ". Kept \($0)." } ?? "")
            return .failed(id: id, reason: reason, revertedTo: back)
        }
    }

    /// A load that does not return within this long fails the select (the previous model is restored).
    var loadTimeout: TimeInterval = 180

    struct LoadTimeout: LocalizedError { var errorDescription: String? { "the load did not finish in time" } }

    /// Runs `op`, failing with `LoadTimeout` when it has not returned after `seconds` (the op keeps running detached; loads are
    /// serialized, so the revert that follows queues behind it).
    static func withTimeout(_ seconds: TimeInterval, _ op: @escaping @MainActor () async throws -> Void) async throws {
        // Unstructured on purpose: a task group would wait for `op` to end even after the timer fired.
        let gate = TimeoutGate()
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let work = Task { @MainActor in
                do { try await op(); gate.finish { c.resume() } } catch { gate.finish { c.resume(throwing: error) } }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
                gate.finish { c.resume(throwing: LoadTimeout()) }
                _ = work
            }
        }
    }

    /// The memory-gate verdict a `select` of `key` would get, without touching the resident model.
    func gate(_ key: String) -> [String: Any] {
        let r = resolve(key)
        guard let path = r.path else { return ["id": key, "downloaded": false] }
        let id = (path as NSString).lastPathComponent
        let resident = host?.modelSizeBytes ?? 0
        let c = ModelFit.classify(r, residentLLMBytes: resident)
        let p = (settings().contextParams(forModelID: id) ?? ContextInitParams()).normalized()
        let plan = ModelFit.contextPlan(r, params: p, residentLLMBytes: resident)
        return ["id": id, "downloaded": true, "fit": fit(r, resident).rawValue, "nCtx": plan.effective, "nCtxAutomatic": plan.automatic,
                "needMB": c.needMB, "headroomMB": c.headroomMB]
    }

    private func superseded(_ id: String) -> SelectOutcome {
        supersededCount += 1
        logger.info("[model] select superseded id=\(id) by=\(pendingID ?? "?")")
        return .superseded(id: id)
    }

    /// The Retry action: re-selects the model that failed (clears a stale bad verdict for a trusted model first).
    @discardableResult
    func retry() async -> SelectOutcome? {
        guard let f = failure else { return nil }
        if let p = resolve(f.id).path { ModelSentinel.shared.clearVerdict(path: p) }
        logger.info("[model] retry id=\(f.id)")
        return await select(f.id)
    }

    #if DEBUG
    func seedFailureForTests(_ f: ModelFailure) { failure = f }
    #endif

    /// Records why boot picked the model it did (surfaced in the drawer and `state.model`).
    func noteBoot(_ d: BootDecision) { notice = d.notice }

    /// The previous launch died while running a context size the user set: tell the user it is automatic again.
    func noteContextRecovery(size: Int, automatic: Int) {
        let text = "Context size \(size) was too large for this phone and was reset to automatic (\(automatic))."
        notice = [notice, text].compactMap { $0 }.joined(separator: " ")
    }

    /// Boot-time failure (the load threw): remember it so the Retry action has a target.
    func recordBootFailure(id: String, reason: String) {
        failure = ModelFailure(id: id, reason: reason)
        notice = "Could not load \(id): \(reason)"
    }

    var json: [String: Any] {
        ["loadState": loadState.label, "pending": pendingID ?? NSNull(), "selectCount": selectCount, "supersededCount": supersededCount,
         "failure": failure.map { ["id": $0.id, "reason": $0.reason] } ?? NSNull(), "notice": notice ?? NSNull(),
         "active": host?.activeModelFile ?? NSNull()]
    }
}

// MARK: - Boot

/// Which model the app loads at launch and why (D06). Pure: every input is passed in, so it is unit-tested.
struct BootDecision: Equatable {
    var file: String
    var path: String?
    var trusted: Bool
    /// Shown to the user when the persisted selection was not used.
    var notice: String?
    /// The persisted model that was marked bad this launch.
    var markedBad: String?
}

enum ModelBoot {
    /// - `active`: persisted `activeModelID`; `lastGood`: persisted `lastGoodModelID`; `stale`: the loading sentinel left by a
    ///   process that died mid-load (with its consecutive count); `crashed`: a crash/GGML_ASSERT flag came with it.
    @MainActor
    static func decide(active: String, lastGood: String, stale: LoadingSentinel?, crashed: Bool, defaultFile: String,
                       resolve: (String) -> ModelResolution, isBad: (String) -> Bool, markBad: (String) -> Void,
                       fit: (ModelResolution) -> ModelFit) -> BootDecision {
        func pick(_ key: String) -> (ModelResolution, String)? {
            guard !key.isEmpty else { return nil }
            let r = resolve(key)
            guard let p = r.path else { return nil }
            return (r, p)
        }
        func decision(_ r: ModelResolution, _ p: String, notice: String? = nil, bad: String? = nil) -> BootDecision {
            BootDecision(file: (p as NSString).lastPathComponent, path: p, trusted: ModelSelector.isTrusted(r), notice: notice, markedBad: bad)
        }
        let dflt = resolve(defaultFile)
        var notice: String?
        var markedBad: String?
        var wanted = pick(active.isEmpty ? defaultFile : active)
        // A leftover loading sentinel: the previous process died while loading that model.
        if let stale, let w = wanted, ModelSelector.same(stale.modelID, w.1) {
            if !ModelSelector.isTrusted(w.0) {
                if stale.staleLaunches >= ModelSentinel.badThreshold || crashed {
                    markBad(w.1)
                    markedBad = (w.1 as NSString).lastPathComponent
                    notice = "\(markedBad ?? "The model") crashed while loading\(crashed ? "" : " twice") and was marked bad."
                    wanted = nil
                } else {
                    notice = "The last launch died while loading \((w.1 as NSString).lastPathComponent); trying once more."
                }
            } else {
                // Default and catalog models are never marked bad: the provider loads them again.
                notice = "The last launch died while loading \((w.1 as NSString).lastPathComponent); loading it again."
            }
        } else if let w = wanted, !ModelSelector.isTrusted(w.0), isBad(w.1) {
            markedBad = (w.1 as NSString).lastPathComponent
            notice = "\(markedBad ?? "The model") is marked bad."
            wanted = nil
        }
        if let w = wanted {
            let f = fit(w.0)
            if f == .wontFit {
                notice = "\((w.1 as NSString).lastPathComponent) no longer fits in memory; using the default model."
                wanted = nil
            } else {
                return decision(w.0, w.1, notice: notice, bad: markedBad)
            }
        } else if !active.isEmpty && pick(active) == nil {
            notice = "\(active) is not downloaded; using the default model."
        }
        // Fall back: the previous known-good model when the active one was bad, else the default.
        if markedBad != nil, let g = pick(lastGood), !ModelSelector.same(g.1, markedBad), ModelSelector.isTrusted(g.0) || !isBad(g.1), fit(g.0) != .wontFit {
            return decision(g.0, g.1, notice: (notice ?? "") + " Using \((g.1 as NSString).lastPathComponent).", bad: markedBad)
        }
        if let d = pick(defaultFile) {
            return decision(d.0, d.1, notice: notice.map { $0 + (markedBad != nil ? " Using the default model." : "") }, bad: markedBad)
        }
        return BootDecision(file: dflt.id, path: nil, trusted: true, notice: notice, markedBad: markedBad)
    }
}
