import Foundation

/// One thing resident in the KV cache (spec 4H, V02): a text token, or a whole image chunk. Text advances the
/// position counter by 1 per token; an image advances it by `pos` (M-RoPE: fewer positions than tokens) while
/// occupying `tokens` cells. Entries compare by value, so an image matches only the same image (UUID string
/// set as the mtmd bitmap id) with the same token and position span.
enum KVEntry: Equatable, Sendable {
    case text(Int32)
    case image(id: String, tokens: Int, pos: Int)

    /// KV cells this entry occupies.
    var cells: Int {
        switch self { case .text: return 1; case .image(_, let t, _): return t }
    }
    /// Positions this entry advances `nPast` by.
    var positions: Int {
        switch self { case .text: return 1; case .image(_, _, let p): return p }
    }
    var isImage: Bool { if case .image = self { return true }; return false }
}

enum KVEntries {
    static func text(_ tokens: [Int32]) -> [KVEntry] { tokens.map { .text($0) } }

    /// KV cells used by `entries[0..<count]`.
    static func cells(_ entries: [KVEntry], count: Int? = nil) -> Int {
        var n = 0
        for e in entries.prefix(count ?? entries.count) { n += e.cells }
        return n
    }

    /// `nPast` after `entries[0..<count]`.
    static func positions(_ entries: [KVEntry], count: Int? = nil) -> Int {
        var n = 0
        for e in entries.prefix(count ?? entries.count) { n += e.positions }
        return n
    }

    /// Cells beyond positions (image tokens whose positions overlap): the live KV holds `nPast + extraCells`.
    static func extraCells(_ entries: [KVEntry]) -> Int { cells(entries) - positions(entries) }

    /// Length of the common prefix of `a` and `b`, at most `limit` entries. An image entry counts only when it
    /// matches whole, so the result is always a chunk boundary.
    static func commonPrefix(_ a: [KVEntry], _ b: [KVEntry], limit: Int) -> Int {
        var n = 0
        let lim = min(limit, a.count, b.count)
        while n < lim, a[n] == b[n] { n += 1 }
        return n
    }

    /// FNV-1a over `entries[0..<count]`. A text entry hashes exactly like `StateCheckpoint.hash` over its token,
    /// so text-only prompts keep the hashes they always had; an image hashes its id bytes and spans.
    static func hash(_ entries: [KVEntry], count: Int) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        @inline(__always) func mix(_ byte: UInt64) { h = (h ^ (byte & 0xff)) &* 0x100000001b3 }
        for e in entries.prefix(count) {
            switch e {
            case .text(let t):
                var v = UInt32(bitPattern: t)
                for _ in 0..<4 { mix(UInt64(v & 0xff)); v >>= 8 }
            case .image(let id, let tokens, let pos):
                mix(0xA5)
                for b in id.utf8 { mix(UInt64(b)) }
                var v = UInt64(tokens) << 20 | UInt64(pos)
                for _ in 0..<8 { mix(v & 0xff); v >>= 8 }
            }
        }
        return h
    }
}

/// How the prompt's images are named in text: one random marker per launch (never guessable by a transcript).
enum MediaMarker {
    /// `<__media_<random hex>__>`, made once per launch; the mtmd context is created with it, so the text the
    /// templates render and the text mtmd splits on agree.
    static let current: String = {
        var g = SystemRandomNumberGenerator()
        return "<__media_" + String(UInt64.random(in: 1...UInt64.max, using: &g), radix: 16) + "__>"
    }()

    /// `<__media__>` (mtmd's default) and every `<__media_...__>` form.
    static let pattern = try! NSRegularExpression(pattern: "<__media_[0-9A-Za-z_]*__>|<__media__>")

    /// The markers that precede a message's text: one per image.
    static func prefix(forImages n: Int) -> String { String(repeating: current, count: max(0, n)) }

    /// Number of live markers in `text`.
    static func count(in text: String) -> Int {
        var n = 0, from = text.startIndex
        while let r = text.range(of: current, range: from..<text.endIndex) { n += 1; from = r.upperBound }
        return n
    }
}

/// Older image turns collapse to this text (spec 4H): only the newest image set stays an image.
enum ImageHistory {
    static let collapsedText = "(camera image)"

    /// Keeps `images` only on the newest message that has any, when they still hold their pixels (restored pixel-less after a relaunch,
    /// the AI can no longer see them, so none stays); every other message that had images loses them and gets `(camera image)`
    /// in front of its text. Pure; the order of messages is unchanged.
    static func collapseOlder(_ messages: [ChatMessage]) -> [ChatMessage] {
        guard let newest = messages.lastIndex(where: { !$0.images.isEmpty }) else { return messages }
        guard messages[newest].images.allSatisfy(\.hasPixels) else { return collapseAll(messages) }
        var out = messages
        for i in out.indices where !out[i].images.isEmpty && i != newest {
            out[i].images = []; out[i].frameCount = 0; out[i].tokens = nil; out[i].sourceID = nil
            out[i].content = out[i].content.isEmpty ? collapsedText : collapsedText + " " + out[i].content
        }
        return out
    }

    /// No projector: every image becomes `(camera image)` text.
    static func collapseAll(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.map { m in
            guard !m.images.isEmpty else { return m }
            var c = m
            c.images = []; c.frameCount = 0; c.tokens = nil; c.sourceID = nil
            c.content = c.content.isEmpty ? collapsedText : collapsedText + " " + c.content
            return c
        }
    }

    /// Index (in `messages`) of the newest message with images, nil when none.
    static func newestImageIndex(_ messages: [ChatMessage]) -> Int? { messages.lastIndex(where: { !$0.images.isEmpty }) }
}
