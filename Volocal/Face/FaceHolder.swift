import Combine
import Foundation

/// Interim face driver (F04) until F03's `FaceController` lands. It springs (F01 `ExpressionSpring`) toward the
/// expression of the current mood (F02), takes the mouth from the speaker output level, and adds a periodic
/// blink and a little idle drift so the face is alive. `tick(now:)` runs inside the Canvas closure every frame:
/// pure value maths on a POD, no allocation. It does NOT publish per frame, and it never reads pipeline text.
@MainActor
final class FaceHolder {
    static let shared = FaceHolder()

    private(set) var mood: Mood = .neutral
    private(set) var intensity = 2
    private(set) var target = ExpressionParams.neutral
    private(set) var current = ExpressionParams.neutral
    /// Accent colour of the eyes (0...1 RGB), from the `face.accentHex` setting.
    private(set) var accent: (r: Float, g: Float, b: Float) = FaceHolder.parse("#4FC3F7")

    /// Harness: a fixed frame clock (`freeze_face`) so a render is repeatable, and extras forced to 0.
    var frozenNow: Double?
    var extrasOff = false

    private var spring = ExpressionSpring(settleMs: 250)
    private var lastNow: Double = 0
    private var level: Float = 0
    private var blinkStart: Double = -10
    private var nextBlink: Double = 0
    private var relaxAt: Double = 0
    private var levels: AudioLevels?
    private var swapThinking = false
    private var bag = Set<AnyCancellable>()

    /// Seconds after the reply ends that the face keeps its mood before it relaxes to neutral.
    static let relaxAfter: Double = 5

    /// Follows the pipeline's mood events and the accent setting. Idempotent.
    func bind(pipeline: VoicePipeline) {
        guard bag.isEmpty else { return }
        levels = pipeline.sharedAudio.bridge.levels
        pipeline.$currentMood.sink { [weak self] m in
            guard let m else { return }
            self?.apply(mood: m.mood, intensity: m.intensity)
        }.store(in: &bag)
        pipeline.$state.removeDuplicates().sink { [weak self] s in
            // The mood relaxes a few seconds after the assistant stops speaking.
            if s == .listening || s == .idle { self?.relaxAt = Self.clock() + Self.relaxAfter } else { self?.relaxAt = 0 }
        }.store(in: &bag)
        // D06: while the LLM unloads/loads (a model swap), the face shows its thinking expression, then relaxes.
        ModelSelector.shared.$loadState.removeDuplicates { $0.isBusy == $1.isBusy }.sink { [weak self] st in
            guard let self else { return }
            if st.isBusy { self.apply(mood: .thinking, intensity: 2); self.swapThinking = true }
            else if self.swapThinking { self.swapThinking = false; self.apply(mood: .neutral, intensity: 2) }
        }.store(in: &bag)
        SettingsStore.shared.$face.sink { [weak self] f in self?.accent = Self.parse(f.accentHex) }.store(in: &bag)
    }

    func apply(mood: Mood, intensity: Int) {
        self.mood = mood
        ThermalGovernor.shared.faceSleepy = (mood == .sleepy)   // X04: the sleepy face draws at the 15 fps ceiling
        self.intensity = min(max(intensity, 1), 3)
        target = mood.expression(intensity: self.intensity)
        spring.setSettle(ms: mood.meta.settleMs)
        relaxAt = 0
    }

    /// One frame. `levels.output` is the smoothed-by-the-meter speaker level; the mouth follows it.
    func tick(now rawNow: Double) -> ExpressionParams {
        let now = frozenNow ?? rawNow
        let dt = lastNow == 0 ? Float(1.0 / 60) : Float(min(max(now - lastNow, 0), 0.1))
        lastNow = now
        if relaxAt > 0, now >= relaxAt, mood != .neutral { apply(mood: .neutral, intensity: 2) }
        spring.step(&current, target: target, dt: dt)
        var p = current

        // Mouth from the output level: fast attack, slower release.
        let out = levels?.output ?? 0
        let k: Float = out > level ? min(dt * 30, 1) : min(dt * 8, 1)
        level += (out - level) * k
        if level > 0.02 { p.mouthOpen = min(max(p.mouthOpen, level * 0.95), 1) }

        // Idle life: breathing, gaze drift, blink.
        let t = Float(now)
        p.squash += 0.012 * sinf(t * 1.7)
        p.gazeX += 0.05 * sinf(t * 0.61)
        p.gazeY += 0.04 * sinf(t * 0.47 + 1)
        if nextBlink == 0 { nextBlink = now + 2 }
        if now >= nextBlink {
            blinkStart = now
            nextBlink = now + Double.random(in: 3.5...6.5) / Double(max(p.blinkRate, 0.25))
        }
        let blinkDur = 0.16 / Double(max(p.blinkSpeed, 0.3))
        let bt = (now - blinkStart) / blinkDur
        if bt >= 0, bt < 1 {
            let c = Float(sin(Double.pi * bt))
            p.upperLid = p.upperLid + (0.9 - p.upperLid) * c
        }
        if extrasOff { for f in ExpressionParams.Field.allCases where f.isExtra { p[f] = 0 } }
        return p.clamped()
    }

    /// The clock the canvas draws with: the real frame time, or the frozen one.
    func drawClock(_ frame: Double) -> Double { frozenNow ?? frame }

    static func clock() -> Double { CFAbsoluteTimeGetCurrent() }

    /// "#RRGGBB" -> 0...1 RGB (falls back to the default accent on a malformed value).
    static func parse(_ hex: String) -> (r: Float, g: Float, b: Float) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return (0.31, 0.76, 0.97) }
        return (Float((v >> 16) & 0xFF) / 255, Float((v >> 8) & 0xFF) / 255, Float(v & 0xFF) / 255)
    }
}
