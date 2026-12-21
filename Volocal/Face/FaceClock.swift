import Foundation

/// F03: the face's time source. `frozenNow` (harness `freeze_face`) fixes the clock so a render is repeatable;
/// `wall` is injectable so tests drive time.
struct FaceClock {
    var frozenNow: Double?
    var wall: () -> Double = FaceClock.systemNow

    static func systemNow() -> Double { CFAbsoluteTimeGetCurrent() }

    /// Time to draw/advance with: the frozen time, else `frame`.
    func resolve(_ frame: Double) -> Double { frozenNow ?? frame }
    /// Time for events (mood changes, reactions): the frozen time, else the wall clock.
    func eventNow() -> Double { frozenNow ?? wall() }
}

/// Seeded generator (SplitMix64): blink and saccade jitter are reproducible in tests.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
