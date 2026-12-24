import Foundation

/// Pipeline phase shown to the UI and harness. `.interrupted` is held while the audio session or engine
/// is down (phone call, route change) and clears to `.listening` once the engine is restarted.
enum PipelineState: Equatable {
    case idle
    case listening
    case processing
    case speaking
    case interrupted

    var label: String {
        switch self {
        case .idle: return "Tap to start"
        case .listening: return "Listening..."
        case .processing: return "Thinking..."
        case .speaking: return "Speaking..."
        case .interrupted: return "Audio interrupted..."
        }
    }
}

/// Pure turn bookkeeping extracted from `VoicePipeline` so the race-prone sequences are unit-testable.
///
/// A turn is `beginTurn()` ... then any number of sentence segments queued/started/finished, plus the
/// end of generation. The turn completes (phase -> `.listening`) exactly when generation has finished AND
/// no segment is queued or in flight, no matter which of the two happens last. Every call that names a
/// revision is ignored when that revision is stale (the turn was interrupted or superseded), so late
/// TTS/LLM completions can never corrupt the next turn.
struct TurnTracker: Equatable {
    enum EndReason: String { case complete, interrupted }

    private(set) var revision = 0
    /// Turns started (a barge-in or cancel bumps `revision` but starts no turn).
    private(set) var turnsBegun = 0
    private(set) var phase: PipelineState = .idle
    private(set) var generationFinished = false
    /// Segments queued or in flight for the live turn.
    private(set) var pendingSegments = 0
    private(set) var lastEnd: EndReason?

    var isTurnActive: Bool { phase == .processing || phase == .speaking }

    mutating func startListening() {
        phase = .listening
    }

    mutating func stopListening() {
        revision += 1
        generationFinished = false
        pendingSegments = 0
        phase = .idle
    }

    /// Starts a new turn and returns its revision. Any previous turn becomes stale.
    mutating func beginTurn() -> Int {
        revision += 1
        turnsBegun += 1
        generationFinished = false
        pendingSegments = 0
        phase = .processing
        return revision
    }

    /// A sentence was handed to the speech queue. False when the sentence belongs to a stale turn.
    mutating func segmentQueued(revision rev: Int) -> Bool {
        guard rev == revision, isTurnActive else { return false }
        pendingSegments += 1
        return true
    }

    /// Queued (not yet playing) segments were discarded by an LLM `reset(.restart)`.
    mutating func segmentsDropped(revision rev: Int, count: Int) {
        guard rev == revision, isTurnActive else { return }
        pendingSegments = max(pendingSegments - max(count, 0), 0)
    }

    /// TTS started speaking a queued segment.
    mutating func segmentStarted(revision rev: Int) -> Bool {
        guard rev == revision, isTurnActive else { return false }
        phase = .speaking
        return true
    }

    /// A segment finished speaking. Returns `.complete` when that was the last thing the turn waited on.
    mutating func segmentFinished(revision rev: Int) -> EndReason? {
        guard rev == revision, isTurnActive else { return nil }
        pendingSegments = max(pendingSegments - 1, 0)
        return finishIfIdle()
    }

    /// The LLM stream ended and the sentence buffer was flushed (all sentences already queued).
    mutating func generationEnded(revision rev: Int) -> EndReason? {
        guard rev == revision, isTurnActive else { return nil }
        generationFinished = true
        return finishIfIdle()
    }

    /// Barge-in/cancel. Always invalidates the live turn; returns whether a turn was active.
    @discardableResult
    mutating func interrupt() -> Bool {
        let was = isTurnActive
        revision += 1
        generationFinished = false
        pendingSegments = 0
        if was { lastEnd = .interrupted }
        if phase != .idle { phase = .listening }
        return was
    }

    /// Audio session/engine went down: the turn (if any) is dropped and the phase is held `.interrupted`.
    @discardableResult
    mutating func audioInterrupted() -> Bool {
        let was = interrupt()
        if phase != .idle { phase = .interrupted }
        return was
    }

    /// Engine restarted: resume listening if we were interrupted.
    mutating func audioRecovered(listening: Bool) {
        guard phase == .interrupted else { return }
        phase = listening ? .listening : .idle
    }

    private mutating func finishIfIdle() -> EndReason? {
        guard generationFinished, pendingSegments == 0, isTurnActive else { return nil }
        phase = .listening
        lastEnd = .complete
        return .complete
    }
}
