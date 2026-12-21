import Foundation

/// The remote circuit breaker (R02). Pure state: no clocks of its own, every call passes `now`.
///
/// - Two consecutive counted failures open the breaker; the remote is skipped for `skipSeconds`.
/// - A connect-phase failure (`timeout`/`network`) on a COLD path (no warm answer or success in the last
///   `warmWindow` seconds) is not counted: the router retries a warm-up instead, and only a failed warm-up counts.
/// - A first-content timeout right after a cancelled request (`cancelGrace`) is not counted: the server may still
///   hold the single slot of the request the client abandoned.
/// - A barge-in cancel is never a failure (the router does not report it).
/// - A successful turn or a successful Test connection resets everything.
struct FallbackCoordinator {
    static let skipSeconds: TimeInterval = 30
    static let warmWindow: TimeInterval = 30
    static let cancelGrace: TimeInterval = 5

    enum Verdict: Equatable {
        case counted(consecutive: Int)
        case opened
        /// Cold path: not counted, the caller retries a warm-up.
        case coldRetryWarm
        /// A slot held by the request that was just cancelled: not counted.
        case slotHeld
    }

    private(set) var consecutiveFailures = 0
    private(set) var openUntil: Date?
    private var warmAt: Date?

    func isOpen(_ now: Date) -> Bool { openUntil.map { $0 > now } ?? false }
    func remaining(_ now: Date) -> TimeInterval { openUntil.map { max(0, $0.timeIntervalSince(now)) } ?? 0 }
    func isWarm(_ now: Date) -> Bool { warmAt.map { now.timeIntervalSince($0) <= Self.warmWindow } ?? false }

    mutating func markWarm(_ now: Date) { warmAt = now }

    mutating func recordSuccess(_ now: Date) {
        consecutiveFailures = 0
        openUntil = nil
        warmAt = now
    }

    mutating func reset() {
        consecutiveFailures = 0
        openUntil = nil
    }

    /// `midstream`: content had already arrived. `requestStart`: when the failed request began. `lastCancel`: when
    /// the previous request was cancelled by the user, if ever.
    mutating func recordFailure(reason: String, midstream: Bool, requestStart: Date, lastCancel: Date?, now: Date) -> Verdict {
        if !midstream {
            if reason == "timeout" || reason == "network" || reason == "reasoning_budget" {
                if reason == "timeout", let c = lastCancel, requestStart.timeIntervalSince(c) >= 0, requestStart.timeIntervalSince(c) < Self.cancelGrace {
                    return .slotHeld
                }
                if reason != "reasoning_budget", !isWarm(requestStart) { return .coldRetryWarm }
            }
        }
        return count(now)
    }

    /// A warm-up retried after a cold failure also failed: that is the second strike of "after warm".
    mutating func recordWarmFailure(now: Date) -> Verdict { count(now) }

    private mutating func count(_ now: Date) -> Verdict {
        consecutiveFailures += 1
        if consecutiveFailures >= 2 {
            openUntil = now.addingTimeInterval(Self.skipSeconds)
            return .opened
        }
        return .counted(consecutive: consecutiveFailures)
    }
}
