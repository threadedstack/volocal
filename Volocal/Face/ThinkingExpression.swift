import Foundation

/// L3: how the user's last utterance reads, from its words alone (a local rule, no model call).
enum ThinkingForm: String, CaseIterable, Sendable {
    case question, request, statement, correction, story

    private static let requestOpeners = ["please", "can you", "could you", "would you", "will you", "i need you to", "i want you to", "tell me", "show me",
        "give me", "help me", "let's", "lets", "make", "write", "find", "look", "set", "turn", "open", "play", "remind", "explain", "describe", "list",
        "read", "check", "calculate", "search", "summarize", "translate", "call", "send", "add", "remove", "start", "stop"]
    private static let questionOpeners = ["what", "why", "how", "when", "where", "who", "which", "whose", "is", "are", "do", "does", "did", "was",
        "were", "will", "would", "should", "could", "can", "have", "has", "am", "isn't", "aren't", "don't", "doesn't"]
    private static let correctionOpeners = ["no,", "no ", "nope", "actually", "wrong", "that's not", "that is not", "that isn't", "not what", "i meant",
        "i mean", "i said", "you misunderstood", "you got that wrong", "that's wrong", "correction", "sorry, i meant", "wait, no"]
    private static let storyMarkers = ["yesterday", "last week", "last night", "last year", "once ", "so then", "and then", "remember when", "the other day",
        "when i was", "this morning", "i went", "i was ", "we went", "we were", "it happened", "story"]
    /// A statement this long (words) reads as telling something.
    static let storyWords = 24

    /// The form of `text`. Order: correction, request, question, story, otherwise a statement.
    static func classify(_ text: String) -> ThinkingForm {
        let t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .statement }
        let words = t.split(whereSeparator: { $0.isWhitespace }).count
        if correctionOpeners.contains(where: { t.hasPrefix($0) }) { return .correction }
        if requestOpeners.contains(where: { opener in t == opener || t.hasPrefix(opener + " ") || t.hasPrefix(opener + ",") }) { return .request }
        if t.hasSuffix("?") || questionOpeners.contains(where: { t.hasPrefix($0 + " ") }) { return .question }
        if words >= storyWords || storyMarkers.contains(where: { t.contains($0) }) { return .story }
        return .statement
    }
}

/// L3: the thinking look. Each has a pose (what the face holds, scaled by the wait weight) and a motion loop (eye drift
/// path, blink rhythm, brow and mouth micro-motion). Both are pure functions on `ExpressionParams`: no allocation.
enum ThinkingExpression: String, CaseIterable, Sendable {
    case pondering, curious, amusedRecall, concerned, focused

    /// Share of the periodic blink rate while the look is held.
    var blinkRhythm: Float {
        switch self {
        case .pondering: return 0.65
        case .curious: return 1.3
        case .amusedRecall: return 0.8
        case .concerned: return 1.5
        case .focused: return 0.35
        }
    }

    /// Adds the held pose onto the mood's expression at weight `w` (0...1, grows with the wait).
    func pose(_ p: inout ExpressionParams, w: Float) {
        switch self {
        case .pondering:   // eyes up and to the left, one brow raised
            p.gazeX += -0.35 * w; p.gazeY += -0.45 * w; p.browY += 0.22 * w; p.dBrowY += 0.18 * w
            p.upperLid += 0.08 * w; p.mouthCurve += -0.06 * w; p.mouthWidth *= 1 - 0.15 * w
        case .curious:     // wide eyes, tilted head
            p.eyeH += 0.16 * w; p.eyeW += 0.05 * w; p.pupil += 0.2 * w; p.browY += 0.3 * w
            p.dLidTilt += 0.22 * w; p.dEyeH += 0.08 * w; p.gazeX += 0.18 * w; p.gazeY += -0.15 * w; p.mouthCurve += 0.1 * w
        case .amusedRecall: // half smile, eyes narrowed, looking up and away
            p.mouthCurve += 0.4 * w; p.lowerLid += 0.35 * w; p.eyeH += -0.16 * w; p.gazeX += 0.25 * w; p.gazeY += -0.35 * w
            p.browY += 0.06 * w; p.dUpperLid += 0.12 * w; p.glow += 0.1 * w
        case .concerned:   // brows knit upward in the middle, small frown
            p.browAngle += -0.45 * w; p.browY += 0.18 * w; p.pupil += -0.08 * w; p.mouthCurve += -0.22 * w
            p.mouthWidth *= 1 - 0.2 * w; p.gazeY += 0.08 * w; p.glow += -0.1 * w
        case .focused:     // lids lowered, eyes centred, still
            p.upperLid += 0.3 * w; p.eyeH += -0.12 * w; p.gazeX *= 1 - 0.85 * w; p.gazeY = p.gazeY * (1 - 0.85 * w) - 0.04 * w
            p.pupil += -0.1 * w; p.browAngle += 0.22 * w; p.browY += -0.1 * w; p.mouthCurve += -0.02 * w
        }
    }

    /// The motion loop at time `t` (seconds), strength `w`.
    func motion(_ p: inout ExpressionParams, t: Float, w: Float) {
        switch self {
        case .pondering:
            p.gazeX += 0.14 * w * sinf(t * 0.7); p.gazeY += 0.07 * w * sinf(t * 1.1 + 1)
            p.browY += 0.04 * w * sinf(t * 0.9); p.glow += 0.08 * sinf(2 * .pi * 0.8 * t)
        case .curious:
            p.dLidTilt += 0.1 * w * sinf(t * 1.3); p.gazeX += 0.1 * w * sinf(t * 1.9)
            p.browY += 0.06 * w * sinf(t * 2.3); p.squash += 0.015 * sinf(t * 2.1)
        case .amusedRecall:
            p.mouthCurve += 0.08 * w * sinf(t * 2.1); p.squash += 0.02 * w * sinf(t * 2.6)
            p.lowerLid += 0.06 * w * sinf(t * 2.6 + 0.5); p.gazeX += 0.06 * w * sinf(t * 0.8)
        case .concerned:
            p.browAngle += 0.07 * w * sinf(t * 1.7); p.mouthCurve += 0.03 * w * sinf(t * 1.1)
            p.gazeX += 0.05 * w * sinf(t * 3.1); p.tremble = max(p.tremble, 0.06 * w)
        case .focused:
            p.gazeX += 0.02 * w * sinf(t * 7.3); p.gazeY += 0.015 * w * sinf(t * 5.9)
            p.browY += 0.02 * w * sinf(t * 0.6); p.glow += 0.05 * sinf(2 * .pi * 1.5 * t)
        }
    }
}

/// L3: picks the thinking look at the instant the utterance ends: from the form of the utterance, the mood the
/// conversation is in, and the look shown last (excluded, so it never shows twice in a row).
enum ThinkingChooser {
    /// How well each look fits each form, in `ThinkingExpression.allCases` order.
    private static func formScore(_ f: ThinkingForm, _ e: ThinkingExpression) -> Float {
        switch (f, e) {
        case (.question, .curious): return 3
        case (.question, .pondering): return 2
        case (.question, .focused): return 1
        case (.request, .focused): return 3
        case (.request, .pondering): return 1.5
        case (.request, .curious): return 1
        case (.statement, .pondering): return 2.5
        case (.statement, .curious): return 1.5
        case (.statement, .focused): return 1
        case (.statement, .concerned): return 0.5
        case (.correction, .concerned): return 3
        case (.correction, .focused): return 2
        case (.correction, .pondering): return 1
        case (.story, .amusedRecall): return 2.5
        case (.story, .curious): return 2
        case (.story, .pondering): return 1.5
        case (.story, .concerned): return 1
        default: return 0
        }
    }

    private static func moodScore(_ m: Mood, _ e: ThinkingExpression) -> Float {
        switch m {
        case .happy, .joyful, .excited, .warm, .love, .playful, .silly, .mischievous, .smug, .proud, .relieved:
            return e == .amusedRecall ? 3 : (e == .curious ? 0.5 : 0)
        case .sad, .anxious, .scared, .lonely, .disappointed, .shy, .embarrassed:
            return e == .concerned ? 3 : 0
        case .determined, .attentive, .frustrated, .annoyed, .angry:
            return e == .focused ? 1 : (e == .concerned && m != .attentive ? 0.4 : 0)
        case .curious, .confused, .surprised, .amazed:
            return e == .curious ? 1 : 0
        case .skeptical, .bored, .tired, .sleepy, .thinking:
            return e == .pondering ? 1 : 0
        case .neutral:
            return 0
        }
    }

    /// The best-fitting look other than `previous`. Exact ties go to the first look in declaration order.
    static func choose(form: ThinkingForm, mood: Mood, previous: ThinkingExpression?) -> ThinkingExpression {
        let all = ThinkingExpression.allCases
        var best = all[0], bestScore = -Float.infinity
        for e in all {
            if e == previous { continue }
            let s = formScore(form, e) + moodScore(mood, e)
            if s > bestScore { best = e; bestScore = s }
        }
        return best
    }

    /// The acknowledgement at utterance end: a nod for something to do or fix, a blink for something to answer or hear.
    static func acknowledgement(for form: ThinkingForm) -> FaceReaction {
        switch form {
        case .request, .correction, .statement: return .nod
        case .question, .story: return .blink
        }
    }
}
