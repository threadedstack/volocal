import Foundation

/// Step one of a report's answer (spec section K): a short plain request at the lowest temperature, same messages and tools as the proactive turn,
/// no call allowed, that only tells `[quiet]` from anything else. Quiet ends the report there; anything else is step two, the proactive turn.
/// The pure parts: the request's sampling, its token bound and the reading of its answer.
enum PerceptionDecision {
    enum Answer: String, Equatable, Sendable { case quiet, speak }

    /// What step one found: the answer read, the model's text, how long the request took and the `max_tokens` it carried.
    struct Result: Equatable, Sendable {
        var answer: Answer
        var text: String
        var ms: Int
        var maxTokens: Int
    }

    /// The longest first thing a report answer starts with: the mood tag with the longest mood name and the highest intensity.
    static var longestTag: String {
        let name = Mood.allCases.map(\.rawValue).max { $0.count < $1.count } ?? ""
        return "[mood:\(name):3]"
    }

    /// `max_tokens`: the tokens of `[quiet]` plus those of the longest mood tag (token counts are the server's own), so `[quiet]` behind a tag and a
    /// tag with words after it both fit.
    static func maxTokens(quiet: Int, tag: Int) -> Int { quiet + tag }

    /// A report whose decision was speak must not be dropped: when the proactive turn's answer is `[quiet]` anyway, the turn is asked once more, and
    /// then the line is the answer to a request at the decision's lowest temperature (with the turn's full `max_tokens`).
    enum Path: String, Equatable, Sendable { case first, retry, lowTemp }

    /// The path that follows an answer of `[quiet]` (`reason`) on `path`; nil when the answer stands (the decision was not speak, the loop is backing off (its words are silenced whatever the model says), the quiet came
    /// from a rule of the loop rather than the model, or the last path was tried).
    static func next(after path: Path, quiet reason: ProactiveGate.Reason, decidedSpeak: Bool, suppressed: Bool = false) -> Path? {
        guard decidedSpeak, !suppressed, reason == .quiet else { return nil }
        switch path {
        case .first: return .retry
        case .retry: return .lowTemp
        case .lowTemp: return nil
        }
    }

    /// The decision request's sampling: the lowest temperature the settings allow, every other value as the voice defaults.
    static func sampling(maxTokens: Int) -> SamplingParams { LocalNoteWriter.sampling(maxTokens: maxTokens) }

    /// Quiet when the answer is `[quiet]` (a mood tag in front is looked through, as the proactive turn's gate does); anything else, an empty
    /// answer and a cut-off one included, goes on to step two.
    static func read(_ text: String) -> Answer {
        var gate = ProactiveGate(saidToday: [], suppressed: false)
        return gate.feed(text) == .quiet(.quiet) ? .quiet : .speak
    }
}
