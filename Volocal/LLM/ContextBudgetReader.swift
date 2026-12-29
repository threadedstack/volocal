import Foundation

private let logger = VLog.logger("llm")

/// What `budget_state` and the Brain tab's budget line show: the budget of the path that answers (context plan 4.1, 4.7).
struct BudgetReport: Sendable {
    var budget: ContextBudget
    /// The terms were counted with the loaded tokenizer (false: no model is loaded, counts are UTF-8 bytes).
    var measured: Bool
    /// `local`, or `remote` when the mode sends the conversation to a server.
    var path: String
    /// Where `budget.window` came from.
    var source: WindowSource
    /// The local context the fallback runs with (always the local `n`).
    var localWindow: Int

    var json: [String: Any] {
        var o = budget.json
        o["measured"] = measured; o["path"] = path; o["windowSource"] = source.rawValue; o["localN"] = localWindow
        return o
    }
}

/// The server's reported windows by endpoint and model. A lookup that fails is not kept: the next one asks again.
@MainActor
enum RemoteWindowLookup {
    /// The answer per endpoint and model, `.some(nil)` when the server was asked and reported nothing: it is not asked again until
    /// `refresh` (Test connection, the harness) or the endpoint changes, so the Brain tab never probes the network on every redraw.
    private static var known: [String: Int?] = [:]

    static func reported(_ cfg: RemoteServerConfig, refresh: Bool = false) async -> Int? {
        let key = cfg.baseURL + "|" + cfg.modelName
        if !refresh, let answer = known[key] { return answer }
        let n = await RemoteWindow.fetch(config: cfg)
        known.updateValue(n, forKey: key)
        logger.info("[budget] remote window reported=\(n.map(String.init) ?? "none") endpoint=\(cfg.baseURL)")
        return n
    }

    /// A remote turn is starting and the server was asked before and reported nothing (it may have been down): ask again, once, off the turn.
    static func retryIfUnreported(_ cfg: RemoteServerConfig) {
        guard let answer = known[cfg.baseURL + "|" + cfg.modelName], answer == nil else { return }
        Task { _ = await reported(cfg, refresh: true) }
    }

    /// What the server was last asked and answered, without asking (nil: not asked yet, or it reported nothing).
    static func cached(_ cfg: RemoteServerConfig) -> Int? { known[cfg.baseURL + "|" + cfg.modelName] ?? nil }

    static func forget() { known.removeAll() }
}

extension LLMManager {
    /// The window of the conversation the next turn sends: the local context in `.localOnly`; with a server in the mode, the
    /// remote window of 4.1 (reported, else the user's value, else the local `n`, else the planned size).
    func resolvedWindow(settings: SettingsStore = .shared, refresh: Bool = false) async -> ResolvedWindow {
        let cfg = settings.llm.remote
        let loaded = local.context != nil
        let n = local.contextTokens
        guard settings.llm.mode != .localOnly else { return ResolvedWindow(tokens: n, source: loaded ? .local : .planned) }
        let reported = await RemoteWindowLookup.reported(cfg, refresh: refresh)
        return RemoteWindow.resolve(reported: reported, user: cfg.contextWindow, local: loaded ? n : nil, planned: n)
    }

    /// The memory block a path carries is its own: a remote conversation's request carries the block built for its window (`RemoteHistoryCut.memory`),
    /// the local prompt the one it was built with, so `mem` is the one of the path that answers.
    func forPath(_ budget: ContextBudget, settings: SettingsStore = .shared) -> ContextBudget {
        guard settings.llm.mode != .localOnly else { return budget }
        var b = budget
        b.memory = remoteCut.memory?.tokens ?? 0
        return b
    }

    func budgetReport(settings: SettingsStore = .shared, refresh: Bool = false) async -> BudgetReport {
        let window = await resolvedWindow(settings: settings, refresh: refresh)
        let snap = await local.budgetSnapshot(window: window.tokens)
        return BudgetReport(budget: forPath(snap.budget, settings: settings), measured: snap.measured, path: settings.llm.mode == .localOnly ? "local" : "remote",
                            source: window.source, localWindow: local.contextTokens)
    }
}
