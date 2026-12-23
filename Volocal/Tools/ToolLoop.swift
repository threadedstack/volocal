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
        let enabled = plan.map { $0.tool?.enabled ?? false }
        let units = Self.units(plan.map { $0.tool?.concurrencyGroup })
        let t = Task { [plan, enabled, units] () -> [ToolResult] in
            await withTaskGroup(of: [(Int, ToolResult)].self) { group in
                for unit in units {
                    group.addTask {
                        var out: [(Int, ToolResult)] = []
                        for i in unit { out.append((i, await Self.execute(plan[i].call, tool: plan[i].tool, enabled: enabled[i], context: context))) }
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
        step = nil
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
    private nonisolated static func execute(_ call: ToolCall, tool: (any Tool)?, enabled: Bool, context: ToolContext) async -> ToolResult {
        func fail(_ kind: ToolResult.Kind, _ text: String, final: Bool = false) -> ToolResult {
            ToolResult(callID: call.id, name: call.name, kind: kind, text: text, final: final)
        }
        guard let tool else { return fail(.refused, "unknown tool \(call.name)") }
        guard enabled else { return fail(.refused, "\(call.name) is not available right now") }
        if tool.requiresConfirmation { return fail(.refused, "needs confirmation") }
        if tool.needsNetwork, !context.networkAllowed() { return fail(.refused, "the network is not available") }
        if Task.isCancelled { return fail(.cancelled, "cancelled") }
        let once = OneShot<ToolResult>()
        let runner = Task { let r = await tool.run(call, context: context); once.resolve(r) }
        let timer = Task {
            try? await Task.sleep(for: .seconds(tool.timeout))
            if !Task.isCancelled { once.resolve(fail(.timeout, "timed out after \(Int(tool.timeout.rounded())) s")) }
        }
        var r = await withTaskCancellationHandler { await once.wait() } onCancel: {
            once.resolve(fail(.cancelled, "cancelled")); runner.cancel(); timer.cancel()
        }
        runner.cancel(); timer.cancel()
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

/// A value resolved once; later resolves are ignored.
private final class OneShot<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    private var cont: CheckedContinuation<T, Never>?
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
