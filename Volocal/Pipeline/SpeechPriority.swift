import Foundation

/// Scheduling rules that keep speech flowing when synthesis is not faster than real time (a warm phone).
///
/// Why: the LLM decodes far faster than speech is spoken, and its decode steps compete with CoreML synthesis for the
/// CPU/SoC. Synthesis is slower while it decodes (rateBusy < rateIdle), and once synthesis is slower than real time
/// every second of decode time becomes a second of silence for the listener. So whenever a sentence is already
/// waiting behind the one in synthesis and the audio queued is short, the LLM waits. It decodes until it is one
/// sentence ahead (synthesis never idles for text) and whenever the queue holds enough audio to cover decode steps.
enum SpeechPriority {
    /// Queued audio (playback seconds) that covers LLM work done while synthesis is idle.
    static let comfortLead = 6.0
    /// Upper bound for one yield (a stuck synthesis can never freeze the LLM).
    static let maxYieldSeconds = 20.0
    static let pollMs = 40

    /// Synthesis of a clause is slower than real time while the LLM decodes (or the phone is thermally limited):
    /// the only case where decoding costs the listener anything.
    static func speechIsContended(serializeAtThermalLevel: Bool, rateBusy: Double) -> Bool {
        serializeAtThermalLevel || rateBusy < 1.0
    }

    /// True when the LLM must pause before decoding the next token.
    static func llmShouldYield(sentenceWaiting: Bool, leadSeconds: Double, contended: Bool) -> Bool {
        contended && sentenceWaiting && leadSeconds < comfortLead
    }

    /// Waits while `shouldYield()` holds (polling), at most `maxYieldSeconds`. Returns the seconds waited.
    @MainActor
    static func waitWhileBehind(pollMs: Int = SpeechPriority.pollMs, maxSeconds: Double = SpeechPriority.maxYieldSeconds,
                                shouldYield: @MainActor () -> Bool) async -> Double {
        guard shouldYield() else { return 0 }
        let start = CFAbsoluteTimeGetCurrent()
        while shouldYield(), !Task.isCancelled, CFAbsoluteTimeGetCurrent() - start < maxSeconds {
            try? await Task.sleep(for: .milliseconds(pollMs))
        }
        return CFAbsoluteTimeGetCurrent() - start
    }

    /// Longest text (characters) one synthesis call should get. Synthesis slower than real time makes every call
    /// start with a rebuffer of about `audio * (1/rate - 1)`; short calls keep each such pause short and place it at a
    /// clause boundary. nil = leave sentences whole (synthesis comfortably faster than real time).
    static func clauseLimit(rateIdle: Double, serialize: Bool) -> Int? {
        if serialize || rateIdle < 1.15 { return 80 }
        return nil
    }

    /// Decode steps per audio frame for the next synthesis call, from the speed the last call reached (audio seconds
    /// per wall second, relative to the playback speed) with `current` steps. Synthesis that cannot stay ahead of
    /// playback halves its steps (quarters them when far behind); it gets them back only with enough margin that the
    /// doubled work would still be faster than real time.
    static func synthesisSteps(current: Int, rate: Double, full: Int) -> Int {
        if rate < 0.75 { return max(current / 4, 1) }
        if rate < 1.1 { return max(current / 2, 1) }
        if rate > 2.0 { return min(current * 2, full) }
        return current
    }
}
