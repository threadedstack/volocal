import Foundation

private let logger = VLog.logger("tool")

/// Runs the tool calls of one assistant step (spec 4I): concurrently in a task group (each with its own timeout),
/// calls whose tools share a `concurrencyGroup` one after the other, results returned together in call order.
/// A barge-in or backgrounding (`cancel()`) ends everything running with `cancelled`.
///
/// The rounds themselves are driven by the pipeline (it owns the reply stream): after each step it records the
/// results in `Rounds` and asks again only while `Rounds.offersTools`.
@MainActor
final class ToolLoop {
    static let maxRounds = 3
    /// `Duration` overflows near 1.7e20 s: a user-set limit longer than this is waited for as this long (about ten years).
    nonisolated static let longestSleep: TimeInterval = 3e8

    /// The per-turn round counter: tools stay on offer for the next pass only while rounds remain and some result of
    /// the last step was not final.
    struct Rounds: Equatable {
        private(set) var count = 0
        private(set) var ended = false
        var offersTools: Bool { !ended && count < ToolLoop.maxRounds }
        mutating func record(_ results: [ToolResult]) {
            count += 1
            if !results.isEmpty, results.allSatisfy(\.final) { ended = true }
        }
    }

    let registry: ToolRegistry
    init(registry: ToolRegistry) { self.registry = registry }

    private var step: Task<[ToolResult], Never>?
    /// Steps run and calls run since launch (harness `tool_state`).
    private(set) var stepsRun = 0
    private(set) var callsRun = 0

    /// Cancels the running step (barge-in, background): every unfinished call ends `cancelled`.
    func cancel() { step?.cancel() }

    /// Runs one step. Results are in the order of `calls`.
    func run(_ calls: [ToolCall], context: ToolContext) async -> [ToolResult] {
        guard !calls.isEmpty else { return [] }
        stepsRun += 1; callsRun += calls.count
        let plan = calls.map { Plan(call: $0, tool: registry.tool(named: $0.name)) }
        let limits = plan.map { p in p.tool.flatMap { ToolLimits.shared.limit(for: $0) } }
        let enabled = plan.map { $0.tool?.enabled ?? false }
        let units = Self.units(plan.map { $0.tool?.concurrencyGroup })
        let t = Task { [plan, enabled, units, limits] () -> [ToolResult] in
            await withTaskGroup(of: [(Int, ToolResult)].self) { group in
                for unit in units {
                    group.addTask {
                        var out: [(Int, ToolResult)] = []
                        var previous: (name: String, done: Flag)?   // the last call of this group and whether its `run` has returned
                        for i in unit {
                            let p = plan[i]
                            // A group's calls overlap never: the next waits until the previous `run` has actually returned
                            // (a timed-out tool that ignores cancellation holds the group), for at most its own timeout.
                            if let prev = previous, !prev.done.isSet, p.tool != nil {
                                if await !prev.done.wait(upTo: limits[i]) {
                                    if Task.isCancelled {
                                        out.append((i, ToolResult(callID: p.call.id, name: p.call.name, kind: .cancelled, text: "cancelled")))
                                        continue
                                    }
                                    out.append((i, ToolResult(callID: p.call.id, name: p.call.name, kind: .timeout,
                                                              text: "\(prev.name) is still running (same group)")))
                                    continue
                                }
                            }
                            let done = Flag()
                            out.append((i, await Self.execute(p.call, tool: p.tool, enabled: enabled[i], context: context, limit: limits[i], done: done)))
                            if p.tool?.concurrencyGroup != nil { previous = (p.call.name, done) }
                        }
                        return out
                    }
                }
                var all: [(Int, ToolResult)] = []
                for await part in group { all += part }
                return all.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }
        step = t
        let results = await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }
        if step == t { step = nil }   // only our own handle: a newer step may have replaced it
        for r in results { logger.info("[tool] \(r.name) -> \(r.kind.rawValue) final=\(r.final) chars=\(r.text?.count ?? 0) images=\(r.images.count)") }
        return results
    }

    private struct Plan: Sendable { let call: ToolCall; let tool: (any Tool)? }

    /// Indices grouped so that calls sharing a concurrency group stay in one sequence (in call order).
    nonisolated static func units(_ groups: [String?]) -> [[Int]] {
        var units: [[Int]] = [], byGroup: [String: Int] = [:]
        for (i, g) in groups.enumerated() {
            if let g { if let u = byGroup[g] { units[u].append(i) } else { byGroup[g] = units.count; units.append([i]) } }
            else { units.append([i]) }
        }
        return units
    }

    // MARK: One call

    /// One call, bounded by the tool's timeout and cancellable at any moment, even when the tool ignores cancellation.
    private nonisolated static func execute(_ call: ToolCall, tool: (any Tool)?, enabled: Bool, context: ToolContext, limit: TimeInterval?, done: Flag) async -> ToolResult {
        func fail(_ kind: ToolResult.Kind, _ text: String, final: Bool = false) -> ToolResult {
            ToolResult(callID: call.id, name: call.name, kind: kind, text: text, final: final)
        }
        guard let tool else { done.set(); return fail(.refused, "unknown tool \(call.name)") }
        if let bad = call.invalidArguments { done.set(); return fail(.error, "invalid arguments: \(String(bad.prefix(200)))") }
        guard enabled else { done.set(); return fail(.refused, "\(call.name) is not available right now") }
        if tool.requiresConfirmation { done.set(); return fail(.refused, "needs confirmation") }
        if tool.needsNetwork, !context.networkAllowed() { done.set(); return fail(.refused, "the network is not available") }
        if Task.isCancelled { done.set(); return fail(.cancelled, "cancelled") }
        let once = OneShot<ToolResult>()
        let runner = Task {
            let r = await tool.run(call, context: context)
            if once.isResolved { logger.info("[tool] \(call.name) returned after its call ended") }
            done.set(); once.resolve(r)
        }
        // Only a limit the tool declares (or the user set) ends a call; otherwise it runs until it finishes or is cancelled.
        let timer = Task {
            guard let limit else { return }
            try? await Task.sleep(for: .seconds(min(limit, Self.longestSleep)))
            if !Task.isCancelled { once.resolve(fail(.timeout, "timed out after \(String(format: "%g", limit)) s")) }
        }
        var r = await withTaskCancellationHandler { await once.wait() } onCancel: {
            once.resolve(fail(.cancelled, "cancelled")); runner.cancel(); timer.cancel()
        }
        runner.cancel(); timer.cancel()
        if !done.isSet, r.kind == .timeout || r.kind == .cancelled {
            // The tool did not stop when asked: its call is over but `run` is still going (it holds its group until it returns).
            logger.warning("[tool] \(call.name) ignored cancellation after \(r.kind.rawValue): still running (leaked)")
        }
        r.callID = call.id; r.name = call.name
        if let t = r.text { r.text = trim(t, limit: tool.maxResultChars) }
        if r.kind == .timeout || r.kind == .cancelled { r.images = [] }
        return r
    }

    /// Result text cut to `limit` characters, the cut noted.
    nonisolated static func trim(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(max(0, limit))) + "... (truncated)"
    }

    // MARK: Display

    /// One compact line for the transcript and logs: `look -> ok`, `echo_args text=hi -> ok: text=hi`.
    nonisolated static func compactLine(call: ToolCall?, result: ToolResult) -> String {
        var s = result.name
        if let call, !call.args.isEmpty { s += " " + call.args.map { "\($0.key)=\($0.value.text)" }.joined(separator: " ") }
        s += " -> " + result.kind.rawValue
        if let t = result.text, !t.isEmpty, result.kind != .ok || result.images.isEmpty { s += ": " + String(t.prefix(80)) }
        return s
    }
}

/// Set when a call's `run` has returned.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() {
        lock.lock(); value = true; let w = waiters; waiters = []; lock.unlock()
        w.forEach { $0.resume() }
    }
    /// True once set; false when `seconds` pass first.
    func wait(upTo seconds: TimeInterval?) async -> Bool {
        let once = OneShot<Bool>()
        let a = Task { await self.untilSet(); once.resolve(true) }
        let b = Task { if let seconds { try? await Task.sleep(for: .seconds(min(seconds, ToolLoop.longestSleep))); once.resolve(false) } }
        let r = await withTaskCancellationHandler { await once.wait() } onCancel: { once.resolve(false) }
        a.cancel(); b.cancel()
        return r
    }
    private func untilSet() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if value { lock.unlock(); c.resume() } else { waiters.append(c); lock.unlock() }
        }
    }
}

/// A value resolved once; later resolves are ignored.
private final class OneShot<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    private var cont: CheckedContinuation<T, Never>?
    var isResolved: Bool { lock.lock(); defer { lock.unlock() }; return value != nil }
    func resolve(_ v: T) {
        lock.lock()
        guard value == nil else { lock.unlock(); return }
        value = v
        let c = cont; cont = nil
        lock.unlock()
        c?.resume(returning: v)
    }
    func wait() async -> T {
        await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
            lock.lock()
            if let v = value { lock.unlock(); c.resume(returning: v) } else { cont = c; lock.unlock() }
        }
    }
}
