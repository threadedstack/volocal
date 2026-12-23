import Foundation
import os

private let logger = VLog.logger("stt")

/// Cheap energy gate in front of the STT (R3-8): while the mic hears only room noise the ASR is not run, so
/// idle listening costs almost no Neural Engine time. When speech energy appears the gate opens, the ASR is
/// reset (it skipped audio) and the last `preRollSec` of audio is replayed so no word start is lost; it closes
/// again after `hangoverSec` of quiet, which is longer than the model's EOU prediction latency plus the 300 ms debounce (measured on the device: 1.2 s was too short, the gate closed before the EOU fired).
struct EnergyVADGate<Item> {
    struct Config {
        var preRollSec = 0.3
        var hangoverSec = 2.5
        /// Absolute RMS floor for opening (about -48 dBFS).
        var minOpenRMS: Float = 0.004
        /// Open at this multiple of the tracked noise floor.
        var floorMultiple: Float = 3
    }

    struct Output {
        /// Reset the ASR before feeding `forward` (the gate just opened after skipping audio).
        var reset = false
        /// Items to feed the ASR, oldest first. Empty = skip the chunk.
        var forward: [Item] = []
    }

    private(set) var isOpen = false
    private(set) var noiseFloor: Float = 0.001
    private var quietSec = 0.0
    private var recent: [(item: Item, sec: Double)] = []
    var config: Config

    init(config: Config = Config()) { self.config = config }

    var openThreshold: Float { max(config.minOpenRMS, noiseFloor * config.floorMultiple) }

    mutating func reset() {
        isOpen = false
        quietSec = 0
        recent.removeAll()
    }

    /// The gate is held open from outside (the assistant is speaking, or just stopped): every chunk goes to the ASR, the
    /// hangover never runs, and a closed gate opens at once with the pre-roll (and one ASR reset), so the recogniser is
    /// already running, continuously, when a barge-in begins. Interrupting words are then never the audio that arrives
    /// after a cold reset (spec 3: a barge-in never loses the user's words).
    mutating func hold(_ item: Item) -> Output {
        quietSec = 0
        if isOpen { return Output(forward: [item]) }
        isOpen = true
        var out = Output(reset: true, forward: recent.map(\.item))
        out.forward.append(item)
        recent.removeAll()
        return out
    }

    mutating func feed(_ item: Item, rms: Float, durationSec: Double) -> Output {
        let loud = rms >= openThreshold
        if isOpen {
            quietSec = loud ? 0 : quietSec + durationSec
            if quietSec > config.hangoverSec {
                isOpen = false
                quietSec = 0
                recent.removeAll()
                noiseFloor = rms
                return Output()
            }
            return Output(forward: [item])
        }
        if loud {
            isOpen = true
            quietSec = 0
            var out = Output(reset: true, forward: recent.map(\.item))
            out.forward.append(item)
            recent.removeAll()
            return out
        }
        noiseFloor = noiseFloor * 0.9 + rms * 0.1
        recent.append((item, durationSec))
        // Keep ~preRollSec of audio, but always at least the newest chunk.
        var total = recent.reduce(0) { $0 + $1.sec }
        while recent.count > 1, total - recent[0].sec >= config.preRollSec {
            total -= recent[0].sec
            recent.removeFirst()
        }
        return Output()
    }
}

/// Shared by the STT loop and the app: whether the gate is wanted, and the duty-cycle statistics
/// (fraction of audio chunks that reached the ASR while the gate was in use).
final class VADGateControl: @unchecked Sendable {
    struct Stats: Equatable {
        var gatedChunks = 0
        var gatedProcessed = 0
        var opens = 0
        var ungatedChunks = 0
        var dutyCycle: Double { gatedChunks == 0 ? 0 : Double(gatedProcessed) / Double(gatedChunks) }
    }

    private let flag: AtomicFlag
    /// Mirror of `SharedAudioEngine.aecActive`. The gate is only applied while hardware echo cancellation (voice
    /// processing) is active: without it the mic is un-conditioned (lower gain, speaker echo), so an energy gate
    /// would miss quiet speech or open on the assistant's own voice, and every chunk goes to the ASR instead.
    private let aecFlag: AtomicFlag?
    private let lock = OSAllocatedUnfairLock(initialState: Stats())

    init(flag: AtomicFlag = AtomicFlag(), aecFlag: AtomicFlag? = nil) { self.flag = flag; self.aecFlag = aecFlag }

    /// Gate wanted by the governor (thermal / forced), regardless of the AEC state.
    var wanted: Bool { flag.value }
    var aecActive: Bool { aecFlag?.value ?? true }
    /// Gate applied to this chunk: wanted AND the echo canceller is active (R3-8).
    var enabled: Bool { flag.value && aecActive }
    func setEnabled(_ v: Bool) { flag.set(v) }
    var stats: Stats { lock.withLock { $0 } }
    func resetStats() { lock.withLock { $0 = Stats() } }
    func note(gated: Bool, processed: Int, opened: Bool) {
        lock.withLock {
            if gated { $0.gatedChunks += 1; $0.gatedProcessed += processed; if opened { $0.opens += 1 } }
            else { $0.ungatedChunks += 1 }
        }
    }
}
