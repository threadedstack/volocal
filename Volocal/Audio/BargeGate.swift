import Foundation

/// Fixed-size peak-hold over time (A02b, R3-17). Values are bucketed into 25 ms slots on a circular array, so
/// recording never allocates (safe on the audio thread under a try-lock) and the maximum over any trailing
/// window up to `capacitySeconds` is a bounded loop.
struct PeakHoldRing: Equatable {
    static let bucketSeconds = 0.025
    static let bucketCount = 320
    static var capacitySeconds: Double { Double(bucketCount) * bucketSeconds }

    private var stamp = [Int](repeating: Int.min, count: PeakHoldRing.bucketCount)
    private var peak = [Float](repeating: 0, count: PeakHoldRing.bucketCount)

    private static func slot(_ bucket: Int) -> Int { ((bucket % bucketCount) + bucketCount) % bucketCount }

    mutating func record(_ value: Float, at time: Double) {
        let b = Int((time / Self.bucketSeconds).rounded(.down))
        let i = Self.slot(b)
        if stamp[i] != b { stamp[i] = b; peak[i] = value } else if value > peak[i] { peak[i] = value }
    }

    /// The input sample that best clears the gate, judged against the output level AT THE SAME MOMENT (R3-17).
    /// Every input bucket in `[now - window, now]` is compared with the output peak-held over the `hold` seconds
    /// before that bucket (the output tap leads the acoustic path, so an echo heard at time t came from output at
    /// most `hold` earlier). Returns that bucket's input level and its output hold; (0, current hold) when the
    /// window is empty. Comparing like with like is what lets the input window be long (partials arrive late and
    /// speech has pauses) without an echo of an old loud syllable passing against a quieter, newer output.
    func alignedPeak(against output: PeakHoldRing, window: Double, hold: Double, margin: Float, floor: Float,
                     at now: Double) -> (input: Float, output: Float) {
        let hi = Int((now / Self.bucketSeconds).rounded(.down))
        let span = min(max(Int((window / Self.bucketSeconds).rounded(.up)), 0), Self.bucketCount - 1)
        var best: (input: Float, output: Float) = (0, output.peak(window: hold, at: now))
        var bestSlack = -Float.infinity
        var b = hi - span
        while b <= hi {
            let i = Self.slot(b)
            if stamp[i] == b {
                let level = peak[i]
                let held = output.peak(window: hold, at: (Double(b) + 0.5) * Self.bucketSeconds)
                let slack = level - max(floor, held - margin)
                if slack > bestSlack { bestSlack = slack; best = (level, held) }
            }
            b += 1
        }
        return best
    }

    /// Near-end speech measure (barge-in, no recogniser involved): how many input buckets in `[now - window, now]`
    /// clear the same aligned level the gate uses (`max(floor, outputHeldBefore - margin)`), out of how many the
    /// window spans. Residual echo cannot stay above the aligned output for long; a nearby voice can.
    func alignedRun(against output: PeakHoldRing, window: Double, hold: Double, margin: Float, floor: Float,
                    at now: Double) -> (above: Int, buckets: Int) {
        let hi = Int((now / Self.bucketSeconds).rounded(.down))
        let span = min(max(Int((window / Self.bucketSeconds).rounded(.up)), 0), Self.bucketCount - 1)
        var above = 0
        var b = hi - span
        while b <= hi {
            let i = Self.slot(b)
            if stamp[i] == b {
                let held = output.peak(window: hold, at: (Double(b) + 0.5) * Self.bucketSeconds)
                if peak[i] >= max(floor, held - margin) { above += 1 }
            }
            b += 1
        }
        return (above, span + 1)
    }

    /// Level recorded in `bucket`, nil when nothing was.
    func value(bucket b: Int) -> Float? { let i = Self.slot(b); return stamp[i] == b ? peak[i] : nil }

    /// The newest complete bucket (the one before `now`'s): its index and level, nil when nothing was recorded in it.
    func lastCompleteBucket(at now: Double) -> (bucket: Int, level: Float)? {
        let b = Int((now / Self.bucketSeconds).rounded(.down)) - 1
        let i = Self.slot(b)
        return stamp[i] == b ? (b, peak[i]) : nil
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
    /// The input must also reach `outputPeak - margin` (0.15 = 7.5 dB on the -60...-10 dB map).
    var margin: Float = 0.15
    /// No barge-in this long after TTS starts or the engine (re)starts / VP toggles.
    var graceMs = 1000.0
    /// Output peak-hold (R3-17: ~350 ms, because the output tap leads the speaker/acoustic path). Each input moment is
    /// compared with the output held over the 350 ms BEFORE it (`PeakHoldRing.alignedPeak`), so `inputWindowMs`, how far
    /// back an input moment may lie, is free of the echo-timing constraint: it only has to span ASR partial lag and
    /// the pauses inside the interrupting words (measured on device: the 3rd word's partial arrives ~0.7-1 s after
    /// the words began and the last 150 ms can be a pause).
    var outputWindowMs = 350.0
    var inputWindowMs = 800.0
    /// Near-end speech detection from the post-AEC mic level alone (see `NearEndDetector`): the span the level must
    /// clear the aligned gate level over (>= 60% of its buckets, at least 3), so a voice is noticed ~100 ms after it
    /// starts instead of when the recogniser has three words. Short on purpose: over loud playback the voice
    /// processing lets a voice through only in fragments until the playback is ducked.
    var nearEndMs = 50.0
    /// Playback gain while near-end speech is heard (0...1): ducking gives the canceller and the recogniser a clean
    /// near-end signal while the word criterion confirms. Ramped down in `duckRampMs`, back up in `duckRestoreMs`.
    var duckGain: Float = 0.1
    var duckRampMs = 30.0
    var duckRestoreMs = 400.0
    /// Stay ducked this long after the last near-end sample; no confirmation by then restores the volume.
    var duckHoldMs = 1200.0
    /// A near-end episode nobody confirmed within this long was the echo itself (the speaker-to-mic path got louder
    /// than measured): the volume comes back and the echo return is measured again.
    var duckMaxMs = 2500.0
    /// Interruption by level alone: near-end speech that stays `sustainMargin` above the gate level (and at least at
    /// `sustainFloor`) over `sustainMs` stops the reply without waiting for the recogniser's words.
    var sustainMs = 450.0
    var sustainMargin: Float = 0.2
    var sustainFloor: Float = 0.45
}

/// Decides when to duck playback. Pure: callers pass the level counts (`PeakHoldRing.alignedRun`) and the clock.
struct NearEndDetector: Equatable {
    enum Action: Equatable { case none, duck, restore, expire }
    private(set) var ducked = false
    private var duckedAt = 0.0
    /// When the near-end speech began (detection time minus the detection span); nil while not ducked.
    private(set) var onsetAt: Double?
    private var lastNearEnd = 0.0

    /// At least 60% of the span's buckets (and 2: 50 ms) are above the aligned gate level.
    static func isNearEnd(above: Int, buckets: Int) -> Bool { above >= 2 && above * 5 >= buckets * 3 }

    mutating func reset() { ducked = false; onsetAt = nil; lastNearEnd = 0; duckedAt = 0 }

    mutating func update(above: Int, buckets: Int, now: Double, config: BargeGateConfig) -> Action {
        if ducked, (now - duckedAt) * 1000 >= config.duckMaxMs {
            reset()
            return .expire
        }
        if Self.isNearEnd(above: above, buckets: buckets) {
            lastNearEnd = now
            guard !ducked else { return .none }
            ducked = true
            duckedAt = now
            onsetAt = now - config.nearEndMs / 1000
            return .duck
        }
        if ducked, (now - lastNearEnd) * 1000 >= config.duckHoldMs {
            reset()
            return .restore
        }
        return .none
    }
}

/// Echo return of the speaker-to-mic path on the level map (A02b): how far under the played level the assistant's own
/// voice arrives at the post-AEC mic, measured while it speaks. The gate compares the mic with the echo that is
/// actually expected there (`output + echoReturn`), so with a working canceller (echo far under the output) a voice at
/// normal level clears it over continuous playback, and a leaking echo raises the gate by as much as it leaks.
/// Fixed-size ring plus histogram: recording and reading never allocate.
struct EchoReturnEstimator: Equatable {
    static let capacity = 120          // 3 s of 25 ms buckets
    static let minSamples = 20
    /// Quieter output says nothing about the echo path.
    static let minOutput: Float = 0.3
    private static let bins = 41       // input - output over -1...0 in 0.025 steps

    private var ring = [UInt8](repeating: 0, count: EchoReturnEstimator.capacity)
    private var hist = [Int](repeating: 0, count: EchoReturnEstimator.bins)
    private var count = 0
    private var next = 0
    private var lastBucket = Int.min

    mutating func reset() { self = EchoReturnEstimator() }

    /// One mic bucket with the output peak-held before it (see `PeakHoldRing.alignedPeak`); a bucket counts once.
    mutating func record(bucket: Int, input: Float, output: Float) {
        guard bucket != lastBucket, output >= Self.minOutput else { return }
        lastBucket = bucket
        let d = min(max(input - output, -1), 0)
        let bin = UInt8(((d + 1) * Float(Self.bins - 1)).rounded())
        if count == Self.capacity { hist[Int(ring[next])] -= 1 } else { count += 1 }
        ring[next] = bin
        hist[Int(bin)] += 1
        next = (next + 1) % Self.capacity
    }

    /// Median of `input - output` (-1...0): a voice starting over the playback does not move it before the gate has
    /// heard it. Nil until `minSamples` buckets were measured.
    var value: Float? {
        guard count >= Self.minSamples else { return nil }
        let target = (count + 1) / 2
        var seen = 0
        for i in 0..<Self.bins {
            seen += hist[i]
            if seen >= target { return Float(i) / Float(Self.bins - 1) - 1 }
        }
        return 0
    }

    /// The margin for the aligned comparisons (`output - gateMargin`): `margin` above the expected echo. Without a
    /// measurement the echo is taken to arrive `2 * margin` under the output, which is `margin` itself.
    func gateMargin(_ margin: Float) -> Float { value.map { -$0 - margin } ?? margin }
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
    /// The words heard are the assistant's own reply (see `EchoGuard.isOwnWords`).
    case ownWords = "ownwords"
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
    /// How long before its first decoded word an utterance's audio can have begun.
    static let utteranceLeadSeconds = 1.5

    /// The input look-back never reaches before `anchor + hold` (reply start / engine restart plus the output peak-hold):
    /// the first echo bucket of a reply has no output before it yet, which would clear the gate as if a voice had come
    /// in. A real voice inside the grace period is still judged once the grace ends, because the window then reaches it.
    static func judgedWindow(_ window: Double, now: Double, anchor: Double, hold: Double) -> Double {
        anchor > 0 ? min(window, max(now - anchor - hold, 0.05)) : window
    }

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

/// What the live turn's reply has said, kept for the whole turn. The visible reply (`currentResponse`) is cleared when
/// generation ends, seconds before the speech does; the echo check must still know the words.
struct TurnReply: Equatable {
    private(set) var text = ""
    mutating func append(_ t: String) { text += t }
    mutating func reset() { text = "" }
    func isOwnWords(_ partial: String) -> Bool { EchoGuard.isOwnWords(partial, spoken: text) }
}

enum EchoGuard {
    /// Window after playback end in which an utterance start still counts as echo (reverb, ASR lag).
    static let tailMs = 600.0

    /// Whether a partial transcript heard during playback is the assistant's own words coming back through the
    /// mic: it shares a run of `run` consecutive words with what the assistant is saying. A loud echo can clear
    /// the level gate in the gap between two sentences; the words still give it away. A real interruption
    /// ("stop, wait, tell me about the moon") does not repeat three words of the reply in order.
    static func isOwnWords(_ partial: String, spoken: String, run: Int = 3) -> Bool {
        let heard = words(partial), said = words(spoken)
        guard heard.count >= run, said.count >= run else { return false }
        var grams = Set<String>()
        for i in 0...(said.count - run) { grams.insert(said[i..<(i + run)].joined(separator: " ")) }
        for i in 0...(heard.count - run) where grams.contains(heard[i..<(i + run)].joined(separator: " ")) { return true }
        return false
    }

    private static func words(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).map(String.init)
    }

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
