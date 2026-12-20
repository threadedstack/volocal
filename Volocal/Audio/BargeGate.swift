import Foundation

/// Fixed-size peak-hold over time (A02b, R3-17). Values are bucketed into 25 ms slots on a circular array, so
/// recording never allocates (safe on the audio thread under a try-lock) and the maximum over any trailing
/// window up to `capacitySeconds` is a bounded loop.
struct PeakHoldRing: Equatable {
    static let bucketSeconds = 0.025
    static let bucketCount = 80
    static var capacitySeconds: Double { Double(bucketCount) * bucketSeconds }

    private var stamp = [Int](repeating: Int.min, count: PeakHoldRing.bucketCount)
    private var peak = [Float](repeating: 0, count: PeakHoldRing.bucketCount)

    private static func slot(_ bucket: Int) -> Int { ((bucket % bucketCount) + bucketCount) % bucketCount }

    mutating func record(_ value: Float, at time: Double) {
        let b = Int((time / Self.bucketSeconds).rounded(.down))
        let i = Self.slot(b)
        if stamp[i] != b { stamp[i] = b; peak[i] = value } else if value > peak[i] { peak[i] = value }
    }

    /// Maximum recorded value in `[now - window, now]`.
    func peak(window: Double, at now: Double) -> Float {
        let hi = Int((now / Self.bucketSeconds).rounded(.down))
        let span = min(max(Int((window / Self.bucketSeconds).rounded(.up)), 0), Self.bucketCount - 1)
        var m: Float = 0
        var b = hi - span
        while b <= hi {
            let i = Self.slot(b)
            if stamp[i] == b, peak[i] > m { m = peak[i] }
            b += 1
        }
        return m
    }
}

/// Barge-in thresholds (all user-configurable through `AudioSettings`).
struct BargeGateConfig: Equatable {
    /// Words of a partial transcript that count as speech (3), or `fastWords` (2) held for `fastMs`.
    var minWords = 3
    var fastWords = 2
    var fastMs = 150.0
    /// Input level (0...1, AudioLevels dB map) that is always required.
    var inputFloor: Float = 0.15
    /// The input must also reach `outputPeak - margin` (0.10 = 5 dB on the -60...-10 dB map; 0.15 let a -12 dB loopback echo through on full-length replies).
    var margin: Float = 0.10
    /// No barge-in this long after TTS starts or the engine (re)starts / VP toggles.
    var graceMs = 1000.0
    /// Peak-hold windows. The input window (400 ms) must be covered by the output window PLUS the ~350 ms hold
    /// that absorbs the output tap leading the acoustic path: 750 ms. Measured on device with a shorter output
    /// window, echo recorded 0.6 s earlier (loud) was compared against a quiet moment of the output and passed.
    /// With full-length replies (A02b rework) a loopback echo at -12 dB still passed once at 750 ms (input 0.62 vs
    /// threshold 0.61: the loud output it echoed was older than the window), so the output hold is 1200 ms.
    var outputWindowMs = 1200.0
    var inputWindowMs = 400.0
}

/// Word criterion over successive partial transcripts of one utterance.
struct SpeechWordCriterion: Equatable {
    var config: BargeGateConfig
    private var fastSince: Double?

    init(config: BargeGateConfig = BargeGateConfig()) { self.config = config }

    mutating func reset() { fastSince = nil }

    /// True when `words` meets `minWords`, or `fastWords` have been present for `fastMs`.
    mutating func update(words: Int, now: Double) -> Bool {
        if words >= config.minWords { return true }
        guard words >= config.fastWords else { fastSince = nil; return false }
        if fastSince == nil { fastSince = now }
        return (now - fastSince!) * 1000 >= config.fastMs
    }
}

enum BargeReject: String, Equatable {
    case noAEC = "noaec"
    case grace
    case level
}

/// Level gate for barge-in (A02b). Pure: callers pass the clock and the level estimates.
struct BargeGate: Equatable {
    var config = BargeGateConfig()

    /// Level the input peak must reach: the floor, raised to follow the (peak-held) output level.
    func threshold(outputPeak: Float) -> Float {
        max(config.inputFloor, outputPeak - config.margin)
    }

    /// `lastTTSStart`/`lastRestart` are `CFAbsoluteTime`s (0 = never).
    func evaluate(aecActive: Bool, now: Double, lastTTSStart: Double, lastRestart: Double,
                  inputPeak: Float, outputPeak: Float) -> BargeReject? {
        guard aecActive else { return .noAEC }
        let anchor = max(lastTTSStart, lastRestart)
        if anchor > 0, (now - anchor) * 1000 < config.graceMs { return .grace }
        if inputPeak < threshold(outputPeak: outputPeak) { return .level }
        return nil
    }
}

/// What the pipeline remembers about the utterance in progress (R3-10).
struct UtteranceContext: Equatable {
    /// The first partial arrived while the assistant was speaking, or just after playback ended.
    var startedDuringSpeech: Bool
    /// The barge-in gate passed for this utterance at some point.
    var gatePassed = false
    /// It began only inside the post-playback tail (playback already over), not during playback.
    var tailOnly = false
}

enum EchoDrop: String, Equatable {
    case echo
    case lowInput = "lowinput"
}

enum EchoGuard {
    /// Window after playback end in which an utterance start still counts as echo (reverb, ASR lag).
    static let tailMs = 600.0

    static func startedDuringSpeech(phase: PipelineState, playbackActive: Bool, msSincePlaybackEnd: Double?) -> Bool {
        if phase == .speaking || playbackActive { return true }
        if let ms = msSincePlaybackEnd { return ms >= 0 && ms <= tailMs }
        return false
    }

    /// Whether an ASR end-of-utterance text must be dropped instead of becoming a user turn.
    /// - an utterance that began during speech and never passed the gate is the assistant's own voice;
    /// - without AEC, every ASR turn also needs input above `floor` (peak over the utterance window).
    static func shouldDrop(_ ctx: UtteranceContext?, aecActive: Bool, inputPeak: Float, floor: Float) -> EchoDrop? {
        if let ctx, ctx.startedDuringSpeech, !ctx.gatePassed {
            // A tail-only start (playback over) from a user above the input floor is a real turn: AEC leaves
            // reverb near zero, so a quiet user starting right after playback must not lose the turn.
            if !(ctx.tailOnly && inputPeak >= floor) { return .echo }
        }
        if !aecActive, inputPeak < floor { return .lowInput }
        return nil
    }
}
