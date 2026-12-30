import Foundation

/// A mood change the face applies (`[mood:happy:3]` -> `MoodCue(.happy, 3)`).
struct MoodCue: Equatable, Sendable {
    var mood: Mood
    var intensity: Int
}

/// One unit of speech (M03). `moodAtStart` is the mood the face takes on when THIS segment starts to play (the
/// tag that preceded the segment's text in the reply). A segment with empty `text` (a trailing tag, or text that
/// `TTSText.normalize` reduces to nothing, e.g. `*sighs*`) carries only its mood.
struct SpokenSegment: Equatable, Sendable {
    let index: Int
    let text: String
    let moodAtStart: MoodCue?
    /// A cached acknowledgement (turn flow): already synthesised, played as it is. Its `index` is -1 and it carries no mood.
    var rendered: [Float]? = nil
}

/// What the speech output reports about one segment (decision 2 / R3-12).
struct SegmentHooks {
    /// The first audio buffer of the segment was scheduled on the player ("begun", decided in the same MainActor
    /// turn as the schedule; the restart-vs-continue branch reads it).
    var onBegan: @MainActor () -> Void = {}
    /// The first audio of the segment starts to sound (player running and everything queued before it played):
    /// the moment the face takes the segment's mood.
    var onAudible: @MainActor () -> Void = {}
}

/// The speech output the pipeline drives. `TTSManager` is the real one; tests inject a fake that records order.
@MainActor
protocol SegmentSpeaker: AnyObject {
    /// Synthesises and plays `text`. `epoch` is the playback epoch the caller was started in: frames are not
    /// scheduled once it changed (a restart stopped playback). Returns after synthesis, or after playback with
    /// `waitForPlayback`. `chunks == 0` in the result means nothing was scheduled (empty, failed, timed out).
    func speak(_ text: String, waitForPlayback: Bool, epoch: Int?, hooks: SegmentHooks) async -> TTSManager.SpokenStats
    /// Resolves once everything scheduled so far has played (true), or as soon as `interrupt` returns true (false).
    func finishPlayback(until interrupt: (@MainActor () -> Bool)?) async -> Bool
    /// Plays audio that was synthesised earlier (a cached acknowledgement): scheduled on the player behind whatever is queued, returns once scheduled.
    /// `onPlayedBack` runs when its last sample has played (never after a stop).
    func playRendered(_ samples: [Float], epoch: Int?, hooks: SegmentHooks, onPlayedBack: (@MainActor () -> Void)?) async -> TTSManager.SpokenStats
    /// True while a sentence is being synthesized.
    var isSynthesizing: Bool { get }
    /// Seconds of audio queued ahead of the playhead.
    var queuedLeadSeconds: Double { get }
    /// Stops audio and cancels synthesis.
    func stop()
    /// The current playback epoch (bumped by every stop).
    var playbackEpoch: Int { get }
}

extension SegmentSpeaker {
    func playRendered(_ samples: [Float], epoch: Int?, hooks: SegmentHooks, onPlayedBack: (@MainActor () -> Void)?) async -> TTSManager.SpokenStats { TTSManager.SpokenStats() }
    func finishPlayback() async { _ = await finishPlayback(until: nil) }
}

/// Removes `*stage directions*` from text bound for speech (M03), streaming. `*sighs*`, `*takes a breath*` are
/// dropped with their asterisks; markdown `**bold**` keeps its words (markers dropped); a lone `*` (bullet, an
/// unclosed span) never swallows text: an unterminated span is released as ordinary words. The UI transcript and
/// the prompt history keep the original text; only the speech path goes through this.
struct ActionSpanFilter {
    static let maxSpan = 120
    private var stars = 0
    private var span: String?

    /// Text that is safe to speak now.
    mutating func feed(_ s: String) -> String {
        var out = ""
        for ch in s {
            if span != nil {
                if ch == "*" {
                    if let last = span!.last, !last.isWhitespace { span = nil; continue }   // closed: dropped
                    out += span!; span = nil          // `* foo *`: not a span
                    continue
                }
                if ch == "\n" || span!.count >= Self.maxSpan { out += span!; span = nil; out.append(ch); continue }
                span!.append(ch)
                continue
            }
            if ch == "*" { stars += 1; continue }
            if stars == 1, !ch.isWhitespace { span = String(ch); stars = 0; continue }
            stars = 0
            out.append(ch)
        }
        return out
    }

    /// End of the stream or a boundary (mood tag): an open span becomes ordinary text.
    mutating func finish() -> String {
        defer { span = nil; stars = 0 }
        return span ?? ""
    }

    mutating func reset() { span = nil; stars = 0 }

    /// The whole text in one go (tests, `TTSText`).
    static func strip(_ s: String) -> String {
        var f = ActionSpanFilter()
        return f.feed(s) + f.finish()
    }
}
