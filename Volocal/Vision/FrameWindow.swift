import Foundation

/// The camera frames of the last 10 seconds (spec 4H "Continuous"), newest last. Bounded: frames older than
/// `windowSeconds` and beyond `maxFrames` are dropped, so memory stays flat however fast frames arrive.
struct FrameWindow: Sendable {
    /// How far back a turn may look.
    static let windowSeconds = 10.0
    /// A rolled state that is rebuilt keeps its frames no older than this: half the window, so the oldest frame it keeps has at
    /// least that long before it leaves the window, and the next rebuild is at least that far away.
    static let rebuildKeepSeconds = windowSeconds / 2
    /// Image tokens one turn may spend on frames (spec 4H "Continuous"): 1024, so a smaller interval gives the model more frames per turn,
    /// up to 16 at 64 tokens each.
    static let imageBudget = 1024
    /// The most frames a turn can carry: `imageBudget` at the 64 tokens of a square 256 px frame.
    static let maxFramesPerTurn = imageBudget / 64
    /// Hard cap on held frames: the encoder sustains at most ~7 frames/s, so 60 cover the 10 s window; a 256 px RGB frame is
    /// ~200 KB (12 MB in all). Faster capture than that only thins the oldest end of the window.
    static let maxFrames = 60
    /// Image tokens one frame takes before any has been measured (afterwards `ContinuousFrames.tokensPerFrame` is the measured value).
    static let defaultTokensPerFrame = VisionImageSize.frameTokensEstimate + 2

    struct Entry: Sendable {
        let image: VisionImage
        var encoded = false
    }

    private(set) var entries: [Entry] = []

    var count: Int { entries.count }
    var images: [VisionImage] { entries.map(\.image) }

    mutating func add(_ image: VisionImage, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        entries.append(Entry(image: image))
        prune(now: now)
    }

    mutating func markEncoded(_ id: UUID) {
        if let i = entries.lastIndex(where: { $0.image.id == id }) { entries[i].encoded = true }
    }

    func contains(_ id: UUID) -> Bool { entries.contains { $0.image.id == id } }

    func isEncoded(_ id: UUID) -> Bool { entries.first { $0.image.id == id }?.encoded ?? false }

    mutating func prune(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let oldest = now - Self.windowSeconds
        if let first = entries.firstIndex(where: { $0.image.capturedAt >= oldest }) {
            if first > 0 { entries.removeFirst(first) }
        } else {
            entries.removeAll()
        }
        if entries.count > Self.maxFrames { entries.removeFirst(entries.count - Self.maxFrames) }
    }

    mutating func clear() { entries.removeAll() }

    /// Frames a turn carries: those captured since `since` (the previous reply's end; never older than the window),
    /// at most `imageBudget / tokensPerFrame` of them, evenly spaced over what is available, oldest first, the newest
    /// always included.
    /// `encodedOnly` (the local paths): only frames the encoder already did, plus the single newest frame if it is still pending;
    /// any other unencoded frame is left out, so the turn never encodes more than that one.
    func select(since: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime, tokensPerFrame: Int, budget: Int = FrameWindow.imageBudget, encodedOnly: Bool = false) -> [VisionImage] {
        let candidates = encodedOnly ? entries.enumerated().filter { $0.element.encoded || $0.offset == entries.count - 1 }.map(\.element.image) : entries.map(\.image)
        return Self.pick(candidates, since: max(since, now - Self.windowSeconds), tokensPerFrame: tokensPerFrame, budget: budget)
    }

    /// Image tokens a turn may spend given the loaded context: the system prompt and history (~512) and the reply (256) stay.
    /// A larger share than the prompt fitter allows would be collapsed to text, so the model would never see the frames.
    static func budget(contextTokens: Int) -> Int { min(imageBudget, max(0, contextTokens - 768)) }

    static func pick(_ frames: [VisionImage], since: TimeInterval, tokensPerFrame: Int, budget: Int = FrameWindow.imageBudget) -> [VisionImage] {
        let avail = frames.filter { $0.capturedAt >= since }
        guard !avail.isEmpty else { return [] }
        let cap = min(maxFramesPerTurn, max(1, budget / max(1, tokensPerFrame)))
        let k = min(avail.count, cap)
        if k == avail.count { return avail }
        if k == 1 { return [avail[avail.count - 1]] }
        return (0..<k).map { avail[Int((Double($0) * Double(avail.count - 1) / Double(k - 1)).rounded())] }
    }
}

/// Counters of the continuous-frame pipeline (harness `frame_stats`): frames captured, encoded and dropped, and the
/// time the vision encoder took per frame.
struct FrameCounters: Sendable {
    var captured = 0
    var encoded = 0
    var dropped = 0
    var failed = 0
}

struct FrameStats: Sendable {
    private(set) var counters = FrameCounters()
    /// Encoder milliseconds of the last `maxSamples` frames.
    private(set) var encodeMs: [Double] = []
    static let maxSamples = 512

    mutating func captured() { counters.captured += 1 }
    mutating func dropped() { counters.dropped += 1 }
    mutating func failed() { counters.failed += 1 }
    mutating func encoded(ms: Double) {
        counters.encoded += 1
        encodeMs.append(ms)
        if encodeMs.count > Self.maxSamples { encodeMs.removeFirst(encodeMs.count - Self.maxSamples) }
    }

    /// Percentile `p` (0...1) of `values`, nearest rank; 0 for none.
    static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        return s[min(s.count - 1, max(0, Int((p * Double(s.count)).rounded(.up)) - 1))]
    }
}
