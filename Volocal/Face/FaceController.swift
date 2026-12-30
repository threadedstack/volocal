import Combine
import Foundation
import QuartzCore

/// F03: the face's brain. It springs (F01 `ExpressionSpring`) toward the expression of the current mood (F02) with
/// the pipeline phase layered on top, then adds the fast layers every frame: smoothed mic/speaker levels, idle
/// breathing and gaze drift, saccades, the blinker and one-shot reactions. `tick(now:)` runs inside the Canvas
/// closure every frame: value maths on PODs and fixed buffers, no per-frame allocation. It does NOT publish per
/// frame, and it never reads pipeline text.
@MainActor
final class FaceController: ObservableObject {
    static let shared = FaceController(followSettings: true)

    // MARK: tunables
    static let relaxAfter: Double = 5
    /// Seconds of waiting for the thinking look to reach full strength; it starts at `thinkingMinWeight`.
    static let thinkingRampSec: Double = 6
    static let thinkingMinWeight: Float = 0.45
    /// The interrupted phase is one fast blink, then back to listening.
    static let interruptedSec: Double = 0.18
    static let sleepRampSec: Double = 1.5
    /// Input level that counts as someone being there (keeps the face awake).
    static let activityLevel: Float = 0.25
    static let blinkInterval: ClosedRange<Double> = 3.5...6.5
    static let saccadeInterval: ClosedRange<Double> = 1.5...4.0
    static let saccadeMaxX: Float = 0.15
    static let saccadeMaxY: Float = 0.10
    static let levelAttack: Float = 0.040
    static let levelRelease: Float = 0.200

    // MARK: state
    private(set) var mood: Mood = .neutral
    private(set) var intensity = 2
    /// The mood's expression (F02 table), before phase and fast layers.
    private(set) var target = ExpressionParams.neutral
    /// Mood + phase pose: what the spring moves toward.
    private(set) var layeredTarget = ExpressionParams.neutral
    /// Spring state: mood + phase, no noise or level-driven motion.
    private(set) var current = ExpressionParams.neutral
    /// The last frame handed to the renderer (everything composed).
    private(set) var output = ExpressionParams.neutral
    private(set) var phase: PipelinePhase = .idle
    /// L3: the thinking look being shown (nil outside the thinking phase), the one shown last, and what the utterance end decided.
    private(set) var thinking: ThinkingExpression?
    private(set) var lastThinking: ThinkingExpression?
    private(set) var thinkingForm: ThinkingForm = .statement
    private(set) var thinkingTurns = 0
    /// The acknowledgement fired at the last utterance end: its kind, the phase the face was in, and how many have fired.
    private(set) var lastAck: (kind: FaceReaction, phase: PipelinePhase)?
    private(set) var ackCount = 0
    /// `CACurrentMediaTime()` of the last frame, so the harness can tell whether a canvas is drawing the face.
    private(set) var lastTickMedia: Double = 0
    private(set) var reactions = ReactionRing()
    /// Periodic blinks fired so far and the gap before the latest one (seconds).
    private(set) var blinkCount = 0
    private(set) var lastBlinkGap: Double = 0
    /// The current saccade offset (gaze units), for bounds checks.
    var saccade: (x: Float, y: Float) { (sacX, sacY) }
    /// The slow idle gaze drift added this frame (gaze units); zero when idle motion is off.
    private(set) var drift: (x: Float, y: Float) = (0, 0)
    private(set) var inLevel: Float = 0
    private(set) var outLevel: Float = 0
    /// Accent colour of the eyes (0...1 RGB), from the `face.accentHex` setting.
    private(set) var accent: (r: Float, g: Float, b: Float) = FaceController.parse("#4FC3F7")

    var clock: FaceClock
    var extrasOff = false
    /// Seconds idle before the face falls asleep; 0 = never.
    var sleepAfter: Double = 120 {
        didSet {
            // Changing the delay re-judges a face that is already asleep from idleness: Off (0) or a delay it has not yet
            // been idle for wakes it, so "never sleep" also holds for a face that fell asleep under the old setting.
            guard oldValue != sleepAfter, phase == .sleepy, forcedUntil == 0, lastNow > 0 else { return }
            if sleepAfter <= 0 || lastNow - lastActivity < sleepAfter { noteActivity(lastNow) }
        }
    }
    var idleMotion = true
    /// Test/harness hook: (input, output) levels. Defaults to the pipeline's `AudioLevels`.
    var levelSource: (() -> (Float, Float))?
    var frozenNow: Double? { get { clock.frozenNow } set { clock.frozenNow = newValue } }

    private var spring = ExpressionSpring(settleMs: 250)
    private var rng: SeededRandom
    private var dirty = true
    private var lastNow: Double = 0
    private var relaxAt: Double = 0
    private var pipelinePhase: PipelinePhase = .idle
    private var forcedUntil: Double = 0
    private var phaseSince: Double = 0
    private var sleepStart: Double = 0
    private var lastActivity: Double = 0
    private var blinkStart: Double = -10
    private var blinkDur: Double = 0.16
    private var nextBlink: Double = 0
    private var lastBlinkAt: Double = 0
    private var nextSaccade: Double = 0
    private var sacX: Float = 0, sacY: Float = 0
    private var sacTX: Float = 0, sacTY: Float = 0
    private var levels: AudioLevels?
    private var swapThinking = false
    private var pendingForm: ThinkingForm?
    /// The last mood the conversation set (a mood tag or harness), which the face's relax back to neutral does not erase.
    private var lastTagMood: Mood = .neutral
    private var lastAckAt: Double = -10
    private var bag = Set<AnyCancellable>()
    private let log = VLog.logger("face")

    init(clock: FaceClock = FaceClock(), seed: UInt64 = 0xF4CE, followSettings: Bool = false) {
        self.clock = clock
        self.rng = SeededRandom(seed: seed)
        if followSettings { bindSettings() }
    }

    /// Accent, sleep delay and idle motion follow the face settings (works before the pipeline is ready).
    private func bindSettings() {
        SettingsStore.shared.$face.combineLatest(SettingsStore.shared.$debug).sink { [weak self] f, d in
            guard let self else { return }
            self.accent = Self.parse(f.accentHex)
            // `debug.sleepScale` divides the delay so the sleepy phase can be reached in seconds on a test run.
            self.sleepAfter = Double(f.sleepAfterSec) / max(d.sleepScale, 1)
            self.idleMotion = f.idleMotion
        }.store(in: &settingsBag)
    }
    private var settingsBag = Set<AnyCancellable>()

    // MARK: binding

    /// Follows the pipeline's mood events, state, interruptions and the face settings. Idempotent.
    func bind(pipeline: VoicePipeline) {
        guard bag.isEmpty else { return }
        levels = pipeline.sharedAudio.bridge.levels
        pipeline.$currentMood.sink { [weak self] m in
            guard let m else { return }
            self?.apply(mood: m.mood, intensity: m.intensity)
        }.store(in: &bag)
        pipeline.$state.removeDuplicates().sink { [weak self] s in self?.pipelineState(PipelinePhase(s)) }.store(in: &bag)
        pipeline.utteranceEnded.sink { [weak self] text in self?.utteranceEnded(text) }.store(in: &bag)
        pipeline.interruptEvents.sink { [weak self] r in self?.interrupted(bargeIn: r == .bargeIn) }.store(in: &bag)
        // D06: while the LLM unloads/loads (a model swap), the face shows its thinking expression, then relaxes.
        ModelSelector.shared.$loadState.removeDuplicates { $0.isBusy == $1.isBusy }.sink { [weak self] st in
            guard let self else { return }
            if st.isBusy { self.apply(mood: .thinking, intensity: 2); self.swapThinking = true }
            else if self.swapThinking { self.swapThinking = false; self.apply(mood: .neutral, intensity: 2) }
        }.store(in: &bag)
    }

    // MARK: events

    func apply(mood newMood: Mood, intensity n: Int, hold: Double = 0, relaxing: Bool = false) {
        let now = clock.eventNow()
        let changed = newMood != mood
        mood = newMood
        if !relaxing { lastTagMood = newMood }
        intensity = min(max(n, 1), 3)
        target = newMood.expression(intensity: intensity)
        spring.setSettle(ms: newMood.meta.settleMs)
        relaxAt = hold > 0 ? now + hold : 0
        dirty = true
        if changed, newMood == .surprised || newMood == .amazed || newMood == .scared { trigger(.doubleTake, at: now) }
        noteActivity(now)
    }

    /// The pipeline's state changed. The mood relaxes a few seconds after the assistant stops speaking.
    func pipelineState(_ p: PipelinePhase) {
        let now = clock.eventNow()
        let prev = pipelinePhase
        pipelinePhase = p
        if p == .listening || p == .idle { relaxAt = now + Self.relaxAfter } else { relaxAt = 0 }
        // The acknowledgement normally fired at the utterance end already; a phase change with no utterance event nods here.
        if prev == .listening, p == .thinking, now - lastAckAt > FaceReaction.nod.duration { trigger(.nod, at: now) }
        if prev != p { noteActivity(now) }
        if forcedUntil > 0 { return }
        if phase == .interrupted, p == .listening { return }   // the interrupted blink finishes first
        enter(p, now)
    }

    /// The user's utterance just ended (before the pipeline starts thinking): an immediate nod or blink, and the thinking look
    /// is chosen from the transcript's form, the current mood and the look shown last. Local, no model call.
    func utteranceEnded(_ text: String) {
        utteranceEnded(form: ThinkingForm.classify(text))
    }

    func utteranceEnded(form: ThinkingForm) {
        let now = clock.eventNow()
        pendingForm = form
        thinkingForm = form
        let ack = ThinkingChooser.acknowledgement(for: form)
        lastAck = (ack, phase)
        ackCount += 1
        lastAckAt = now
        trigger(ack, at: now)
        noteActivity(now)
    }

    /// The turn was cut short: the interrupted blink (and a wince for a barge-in), then back to listening.
    func interrupted(bargeIn: Bool) {
        let now = clock.eventNow()
        noteActivity(now)
        forcedUntil = 0
        if bargeIn { trigger(.wince, at: now) }
        startBlink(now, dur: Self.interruptedSec * 0.85)
        enter(.interrupted, now)
    }

    /// Harness `set_phase`: shows `p` for `hold` seconds, then follows the pipeline again.
    func force(phase p: PipelinePhase, hold: Double) {
        let now = clock.eventNow()
        noteActivity(now)
        forcedUntil = hold > 0 ? now + hold : 0
        enter(p, now)
        if p == .interrupted { startBlink(now, dur: Self.interruptedSec * 0.85) }
    }

    /// Jumps straight to the target pose (no spring, no blink in progress). With a frozen clock the spring never
    /// advances, so the gallery renders every mood from exactly its pose, repeatably.
    func snap() {
        layeredTarget = Self.layer(target, phase: phase, sleepW: 0, thinking: thinking, thinkW: thinkingWeight(0))
        current = layeredTarget
        spring.reset()
        blinkStart = -10
        dirty = false
    }

    func trigger(_ r: FaceReaction, at now: Double? = nil) {
        let t = now ?? clock.eventNow()
        reactions.trigger(r, at: t)
        log.info("[face] reaction=\(r.rawValue)")
    }

    private func noteActivity(_ now: Double) {
        lastActivity = now
        if phase == .sleepy, forcedUntil == 0 { enter(pipelinePhase, now) }
    }

    private func enter(_ p: PipelinePhase, _ now: Double) {
        guard p != phase else { return }
        log.info("[face] phase=\(phase.rawValue)->\(p.rawValue)")
        phase = p
        phaseSince = now
        if p == .sleepy { sleepStart = now }
        if p == .thinking {
            let form = pendingForm ?? .statement
            pendingForm = nil
            thinkingTurns += 1
            let e = ThinkingChooser.choose(form: form, mood: lastTagMood, previous: lastThinking)
            thinking = e
            lastThinking = e
            log.info("[face] thinking=\(e.rawValue) form=\(form.rawValue) mood=\(mood.rawValue)")
        } else {
            thinking = nil
            pendingForm = nil
        }
        dirty = true
    }


    private func startBlink(_ now: Double, dur: Double) {
        blinkStart = now
        blinkDur = dur
    }

    // MARK: layering

    /// Mood expression + the phase's pose (a pure function, tested).
    static func layer(_ base: ExpressionParams, phase: PipelinePhase, sleepW: Float, thinking: ThinkingExpression? = nil, thinkW: Float = 1) -> ExpressionParams {
        var p = base
        switch phase {
        case .idle: break
        case .listening:
            p.eyeH *= 1.08; p.pupil += 0.06; p.gazeX *= 0.2; p.gazeY *= 0.2
        case .thinking:
            if let thinking {
                thinking.pose(&p, w: thinkW)
                p.blinkRate *= 1 + (thinking.blinkRhythm - 1) * thinkW
                break
            }
            p.gazeY = min(p.gazeY, 0) - 0.4; p.gazeX += 0.25; p.browY += 0.12
        case .speaking, .interrupted:
            p.gazeX *= 0.2; p.gazeY *= 0.2
        case .sleepy:
            p.upperLid += 0.6 * sleepW; p.eyeH *= 1 - 0.12 * sleepW
            p.blinkRate *= 1 - 0.5 * sleepW; p.blinkSpeed *= 1 - 0.5 * sleepW
            p.glow -= 0.2 * sleepW; p.zzz = max(p.zzz, sleepW); p.gazeY += 0.15 * sleepW
        }
        return p.clamped()
    }

    // MARK: frame

    /// One frame. Pure state advance: the only inputs are `now`, the levels and the settings.
    func tick(now rawNow: Double) -> ExpressionParams {
        lastTickMedia = CACurrentMediaTime()
        let now = clock.resolve(rawNow)
        let frozen = clock.frozenNow != nil
        let dt = lastNow == 0 ? Float(1.0 / 60) : Float(min(max(now - lastNow, 0), 0.1))
        lastNow = now
        if lastActivity == 0 { lastActivity = now }

        // Timers.
        if forcedUntil > 0, now >= forcedUntil { forcedUntil = 0; enter(pipelinePhase, now) }
        if phase == .interrupted, now - phaseSince >= Self.interruptedSec {
            log.info("[face] interrupted->listening ms=\(Int((now - phaseSince) * 1000))")
            enter(.listening, now)
        }
        if relaxAt > 0, now >= relaxAt, mood != .neutral { apply(mood: .neutral, intensity: 2, relaxing: true) }

        // Levels: exponential, fast attack, slower release.
        let (li, lo) = levelSource?() ?? (levels?.input ?? 0, levels?.output ?? 0)
        inLevel += (li - inLevel) * Self.smoothK(dt, li > inLevel ? Self.levelAttack : Self.levelRelease)
        outLevel += (lo - outLevel) * Self.smoothK(dt, lo > outLevel ? Self.levelAttack : Self.levelRelease)
        if !frozen, li > Self.activityLevel { noteActivity(now) }

        // Long idle -> sleepy.
        if !frozen, sleepAfter > 0, forcedUntil == 0, phase == .idle || phase == .listening,
           now - lastActivity >= sleepAfter { enter(.sleepy, now) }

        if dirty || phase == .sleepy || thinking != nil {
            let w = phase == .sleepy ? Float(min(max((now - sleepStart) / Self.sleepRampSec, 0), 1)) : 0
            layeredTarget = Self.layer(target, phase: phase, sleepW: w, thinking: thinking, thinkW: thinkingWeight(now - phaseSince))
            dirty = false
        }
        spring.step(&current, target: layeredTarget, dt: dt)
        var p = current

        // Speaker level drives the mouth and a little eye bounce.
        if outLevel > 0.02 {
            p.mouthOpen = min(max(p.mouthOpen, outLevel * 0.95), 1)
            p.eyeH += 0.06 * outLevel
        }
        if phase == .listening { p.squash += 0.05 * inLevel; p.eyeH += 0.04 * inLevel }

        if !frozen {
            let t = Float(now)
            let gazeScale: Float = (phase == .listening || phase == .speaking) ? 0.3 : 1
            if idleMotion {
                p.squash += 0.012 * sinf(t * 1.7)
                drift = (0.05 * sinf(t * 0.61), 0.04 * sinf(t * 0.47 + 1))
                p.gazeX += drift.x
                p.gazeY += drift.y
                // Saccades: small quick gaze jumps every 1.5-4 s.
                if nextSaccade == 0 { nextSaccade = now + Double.random(in: Self.saccadeInterval, using: &rng) }
                if now >= nextSaccade {
                    sacTX = Float.random(in: -Self.saccadeMaxX...Self.saccadeMaxX, using: &rng)
                    sacTY = Float.random(in: -Self.saccadeMaxY...Self.saccadeMaxY, using: &rng)
                    nextSaccade = now + Double.random(in: Self.saccadeInterval, using: &rng)
                }
                let k = min(dt / 0.06, 1)
                sacX += (sacTX - sacX) * k
                sacY += (sacTY - sacY) * k
                p.gazeX += sacX * gazeScale
                p.gazeY += sacY * gazeScale
            } else {
                // Idle motion off: the face holds still, and a later switch-on starts from rest.
                drift = (0, 0); sacX = 0; sacY = 0; sacTX = 0; sacTY = 0; nextSaccade = 0
            }
            if phase == .thinking, let thinking {
                thinking.motion(&p, t: t, w: thinkingWeight(now - phaseSince))
            } else if phase == .thinking {
                p.glow += 0.12 * sinf(2 * .pi * 1.2 * t)
                p.gazeX += 0.15 * sinf(t * 0.9)
            }
            // Blinker (rate and speed follow the mood).
            if nextBlink == 0 { nextBlink = now + Double.random(in: Self.blinkInterval, using: &rng) / Double(max(p.blinkRate, 0.25)); lastBlinkAt = now }
            if now >= nextBlink, phase != .interrupted {
                startBlink(now, dur: 0.16 / Double(max(p.blinkSpeed, 0.3)))
                log.info("[face] blink dt=\(String(format: "%.1f", now - lastBlinkAt))s")
                lastBlinkGap = now - lastBlinkAt
                blinkCount += 1
                lastBlinkAt = now
                nextBlink = now + Double.random(in: Self.blinkInterval, using: &rng) / Double(max(p.blinkRate, 0.25))
            }
            let bt = (now - blinkStart) / blinkDur
            if bt >= 0, bt < 1 { p.upperLid += (0.9 - p.upperLid) * sinf(.pi * Float(bt)) }

            // One-shot reactions.
            reactions.prune(now: now)
            reactions.forEach { s in
                let u = Float((now - s.start) / s.kind.duration)
                s.kind.apply(s.kind.envelope(u), to: &p)
            }
        }

        if extrasOff { for f in ExpressionParams.Field.allCases where f.isExtra { p[f] = 0 } }
        output = p.clamped()
        return output
    }

    /// Seconds spent in the current phase as of the last frame.
    var thinkingWait: Double { max(lastNow - phaseSince, 0) }

    /// How strongly the thinking look is held after `waited` seconds in the phase: it grows with the wait.
    func thinkingWeight(_ waited: Double) -> Float {
        Self.thinkingMinWeight + (1 - Self.thinkingMinWeight) * Float(min(max(waited / Self.thinkingRampSec, 0), 1))
    }

    /// Exponential smoothing factor for a time constant.
    static func smoothK(_ dt: Float, _ tau: Float) -> Float { 1 - expf(-dt / tau) }

    /// The clock the canvas draws with: the real frame time, or the frozen one.
    func drawClock(_ frame: Double) -> Double { clock.resolve(frame) }

    /// Active reaction envelopes at the last frame, for the harness.
    func reactionStates() -> [[String: Any]] {
        var out = [[String: Any]]()
        reactions.forEach { s in
            let t = lastNow - s.start
            guard t >= 0, t < s.kind.duration else { return }
            out.append(["name": s.kind.rawValue, "t": t, "amp": Double(s.kind.envelope(Float(t / s.kind.duration)))])
        }
        return out
    }

    /// Seconds until the face falls asleep (nil when off or already asleep), for the harness.
    func secondsToSleep() -> Double? {
        guard sleepAfter > 0, phase != .sleepy else { return nil }
        return max(sleepAfter - (lastNow - lastActivity), 0)
    }

    static func clock() -> Double { FaceClock.systemNow() }

    /// "#RRGGBB" -> 0...1 RGB (falls back to the default accent on a malformed value).
    static func parse(_ hex: String) -> (r: Float, g: Float, b: Float) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return (0.31, 0.76, 0.97) }
        return (Float((v >> 16) & 0xFF) / 255, Float((v >> 8) & 0xFF) / 255, Float(v & 0xFF) / 255)
    }
}
