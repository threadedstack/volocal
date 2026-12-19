import Foundation

/// Streaming filter that removes `<think>...</think>` (also `<thinking>`, `<thought>`) from model output so a
/// reasoning block never reaches TTS, the face or history (A04). Tolerates tags split across chunks, drops
/// the whitespace that follows a closing tag, and discards an unterminated block at end of stream.
struct ThinkFilter {
    private static let tags: [(open: String, close: String)] = [
        ("<think>", "</think>"), ("<thinking>", "</thinking>"), ("<thought>", "</thought>"),
    ]

    private var buffer = ""
    private var closing: String?        // non-nil while inside a think block
    private var skipLeadingWhitespace = false

    /// Characters removed so far (think content, not the tags).
    private(set) var strippedChars = 0
    /// Number of think blocks seen (opened).
    private(set) var blocks = 0
    var isInsideThink: Bool { closing != nil }
    /// The tag that ends the open think block (nil outside one).
    var closeTag: String? { closing }

    /// `startInside` is for prompts that end with an already-open think tag (DeepSeek-R1 distills,
    /// Qwen3-thinking-2507): the model then emits only reasoning followed by a bare `</think>`.
    init(startInside: Bool = false) {
        if startInside { closing = "</think>"; blocks = 1 }
    }

    /// True when a rendered prompt ends inside an open think block.
    static func promptEndsInsideThink(_ prompt: String) -> Bool {
        let t = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return tags.contains { t.hasSuffix($0.open) }
    }

    /// Feed a chunk; returns the text that is safe to emit now.
    mutating func feed(_ chunk: String) -> String {
        buffer += chunk
        var out = ""
        loop: while true {
            if let close = closing {
                if let r = buffer.range(of: close) {
                    strippedChars += buffer[..<r.lowerBound].count
                    buffer = String(buffer[r.upperBound...])
                    closing = nil
                    skipLeadingWhitespace = true
                    continue loop
                }
                // Hold only a suffix that could still become the close tag; the rest is think content.
                let hold = Self.partialSuffixLength(buffer, of: [close])
                let drop = buffer.count - hold
                strippedChars += drop
                buffer = String(buffer.suffix(hold))
                break loop
            }
            if skipLeadingWhitespace {
                let trimmed = buffer.drop(while: { $0.isWhitespace })
                buffer = String(trimmed)
                if buffer.isEmpty { break loop }
                skipLeadingWhitespace = false
            }
            // Earliest opening tag.
            var best: (range: Range<String.Index>, close: String)?
            for t in Self.tags {
                if let r = buffer.range(of: t.open), best == nil || r.lowerBound < best!.range.lowerBound {
                    best = (r, t.close)
                }
            }
            if let b = best {
                out += buffer[..<b.range.lowerBound]
                buffer = String(buffer[b.range.upperBound...])
                closing = b.close
                blocks += 1
                continue loop
            }
            let hold = Self.partialSuffixLength(buffer, of: Self.tags.map(\.open))
            out += buffer.dropLast(hold)
            buffer = String(buffer.suffix(hold))
            break loop
        }
        return out
    }

    /// End of stream: held text that never became a tag is emitted; an unclosed think block is discarded.
    mutating func finish() -> String {
        defer { buffer = ""; closing = nil; skipLeadingWhitespace = false }
        if closing != nil { strippedChars += buffer.count; return "" }
        return buffer
    }

    /// Length (in Characters) of the longest suffix of `s` that is a proper prefix of any of `tags`.
    static func partialSuffixLength(_ s: String, of tags: [String]) -> Int {
        var best = 0
        for tag in tags {
            let maxLen = min(s.count, tag.count - 1)
            guard maxLen > best else { continue }
            for n in stride(from: maxLen, to: best, by: -1) where s.hasSuffix(String(tag.prefix(n))) {
                best = n
                break
            }
        }
        return best
    }

    /// Convenience for tests and the harness: run `text` through the filter in `chunking`-sized pieces.
    static func run(_ text: String, chunking: [Int] = [1]) -> (text: String, stripped: Int, blocks: Int) {
        var f = ThinkFilter()
        var out = ""
        let chars = Array(text)
        var i = 0, k = 0
        let sizes = chunking.isEmpty ? [1] : chunking
        while i < chars.count {
            let n = max(1, sizes[k % sizes.count]); k += 1
            let end = min(i + n, chars.count)
            out += f.feed(String(chars[i..<end]))
            i = end
        }
        out += f.finish()
        return (out, f.strippedChars, f.blocks)
    }
}
