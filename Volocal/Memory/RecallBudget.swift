import Foundation

/// How fast prompts are read, measured at run time: tokens read over the seconds it took (context plan 4.10, `v`).
/// Local turns report the tokens a prefill read and its time; remote turns the prompt's tokens over the first-token time.
struct ReadSpeed: Equatable, Sendable {
    private(set) var tokens = 0.0
    private(set) var seconds = 0.0

    mutating func add(tokens: Int, seconds: Double) {
        guard tokens > 0, seconds > 0, seconds.isFinite else { return }
        self.tokens += Double(tokens)
        self.seconds += seconds
    }

    /// nil until a prompt has been read.
    var tokensPerSecond: Double? { seconds > 0 ? tokens / seconds : nil }
}

/// The first-word delays of a model's normal turns (a turn that read no recalled memory), kept to take their median:
/// the default of "Longest wait for memory" (4.7).
struct FirstWordDelays: Equatable, Sendable {
    private(set) var seconds: [Double] = []

    mutating func add(_ s: Double) { if s > 0, s.isFinite { seconds.append(s) } }

    /// nil until one exists.
    var median: Double? {
        guard !seconds.isEmpty else { return nil }
        let sorted = seconds.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}

/// The two ceilings of a recall block (context plan 4.10): the free cells, and the time the user accepts.
enum RecallCeiling {
    /// The wait that applies: the user's setting, else the median first-word delay of the model's normal turns. nil when
    /// neither exists.
    static func wait(user: Double?, median: Double?) -> Double? { user ?? median }

    /// `min(free cells, ⌊v × w⌋)` tokens. With no measured read speed or no wait yet (nothing measured on this model
    /// and no setting) only the free cells bound the block.
    static func tokens(freeCells: Int, readSpeed: Double?, wait: Double?) -> Int {
        let free = max(0, freeCells)
        guard let readSpeed, let wait, readSpeed > 0, wait > 0 else { return free }
        return min(free, Int((readSpeed * wait).rounded(.down)))
    }
}

/// The cells left in the window for a recall block: `H₀ − h − u` of context plan 4.10, with
/// `H₀ = n − system − template − reply reserve` (4.1; the template figure holds the tool block, the role markers and the
/// mood prefill). Everything measured by the caller on the loaded model. One place: `ContextBudget` (C03) replaces it.
enum RecallRoom {
    static func freeCells(contextTokens n: Int, system: Int, template: Int, reserve: Int, history: Int, newest: Int) -> Int {
        max(0, n - system - template - reserve - history - newest)
    }
}

/// What the app has measured of one model: how fast it reads prompts and how long its normal turns take to the first word.
struct ReadMeasurements: Equatable, Sendable {
    var speed = ReadSpeed()
    var delays = FirstWordDelays()
}

/// What the Memory tab shows about the wait: the automatic value now in force (nil until a normal turn has been measured).
@MainActor
final class RecallStatus: ObservableObject {
    static let shared = RecallStatus()
    @Published var autoWait: Double?
}
