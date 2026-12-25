import Foundation

/// Accumulates streaming LLM tokens and emits complete sentences.
/// Detects sentence boundaries at `.`, `!`, `?` followed by whitespace or end-of-stream.
/// Also splits on `:` and `;` as secondary clause boundaries, and forces split at ~200 chars.
final class SentenceBuffer {
    private var buffer = ""

    /// Called when a complete sentence is ready for TTS
    var onSentenceReady: ((String) -> Void)?

    /// Maximum characters before forcing a split at nearest word boundary
    private let maxChars = 200

    /// When set, a sentence longer than this is also split at its last clause boundary (`, ` or a dash) so each
    /// synthesis call is short (a slow synthesizer then pauses briefly at clause boundaries instead of for seconds).
    var clauseLimit: Int?
    private static let minClauseChars = 24

    /// True once the reply's first segment went out. Until then the first sentence is also cut at its first clause
    /// boundary (`, ` or a dash after `minClauseChars`), so a long opening sentence (a remote model that writes
    /// 100+ characters before its first full stop) starts speaking at its first clause, not after the whole sentence.
    private var firstEmitted = false

    private func emit(_ text: String) {
        firstEmitted = true
        onSentenceReady?(text)
    }

    /// Set by the pipeline: true while the audio queued is about to end and nothing is in synthesis or waiting for it
    /// (`SpeechPriority.speechRunsDry`). The first-segment rule then applies to the sentence in the buffer too: speech
    /// goes on with its first clause instead of falling silent until the whole sentence is written.
    var speechRunsDry: (() -> Bool)?

    private func splitFirstClause() {
        guard !firstEmitted || speechRunsDry?() == true else { return }
        splitAtClauses(limit: 0, once: true)
    }

    /// Add a token to the buffer. May trigger onSentenceReady if a sentence boundary is found.
    func append(_ token: String) {
        buffer += token

        // Look for sentence boundaries
        while let range = findSentenceBoundary() {
            let sentence = String(buffer[buffer.startIndex...range.upperBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if !sentence.isEmpty {
                emit(sentence)
            }

            let nextIndex = buffer.index(after: range.upperBound)
            if nextIndex < buffer.endIndex {
                buffer = String(buffer[nextIndex...])
                    .trimmingCharacters(in: .whitespaces)
            } else {
                buffer = ""
            }
        }

        splitFirstClause()
        if let limit = clauseLimit { splitAtClauses(limit: limit) }

        // Force split if buffer exceeds max length
        while buffer.count > maxChars {
            let before = buffer.count
            forceSplitAtWordBoundary()
            if buffer.count >= before { break }
        }
    }

    /// Flush any remaining text in the buffer (call at end of generation)
    func flush() {
        let remaining = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !remaining.isEmpty {
            emit(remaining)
        }
        buffer = ""
    }

    /// The unfinished last word the buffer holds (text after its last whitespace; empty when the buffer ends on
    /// whitespace). Used by the R02 continuation cut: that word is not part of the prefix a new backend continues.
    var trailingPartialWord: String {
        guard let last = buffer.last, !last.isWhitespace else { return "" }
        if let ws = buffer.lastIndex(where: { $0.isWhitespace }) { return String(buffer[buffer.index(after: ws)...]) }
        return buffer
    }

    /// Removes `trailingPartialWord` from the buffer and returns it.
    @discardableResult
    func dropTrailingPartialWord() -> String {
        let w = trailingPartialWord
        if !w.isEmpty { buffer.removeLast(w.count) }
        return w
    }

    /// Reset the buffer
    func reset() {
        firstEmitted = false
        buffer = ""
    }

    // MARK: - Private

    /// `once`: the first clause boundary anywhere in the buffer (the first-segment rule) instead of the last one within `limit`.
    private func splitAtClauses(limit: Int, once: Bool = false) {
        while once || buffer.count > limit {
            var cut: String.Index?
            var offset = 0
            var i = buffer.startIndex
            while i < buffer.endIndex, once || offset < limit {
                let ch = buffer[i]
                let next = buffer.index(after: i)
                if offset >= Self.minClauseChars, next < buffer.endIndex,
                   (ch == "," && buffer[next] == " ") || ch == "\u{2014}" || ch == "\u{2013}" {
                    cut = i
                    if once { break }
                }
                i = next; offset += 1
            }
            guard let c = cut else { return }
            let clause = String(buffer[buffer.startIndex...c]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rest = String(buffer[buffer.index(after: c)...]).trimmingCharacters(in: .whitespaces)
            buffer = rest
            if !clause.isEmpty { emit(clause) }
            if once { return }
        }
    }

    private func findSentenceBoundary() -> Range<String.Index>? {
        for i in buffer.indices {
            let char = buffer[i]
            let nextIndex = buffer.index(after: i)
            guard nextIndex < buffer.endIndex else { continue }
            let nextChar = buffer[nextIndex]

            // CJK / fullwidth terminators end a sentence with no following space (CJK text has none).
            if char == "\u{3002}" || char == "\u{FF01}" || char == "\u{FF1F}" || char == "\u{FF1B}" || char == "\u{FF1A}" || char == "\u{2026}" || char == "\u{FF61}" {
                return i..<i
            }

            // Primary boundaries: .!?
            if char == "!" || char == "?" {
                if nextChar == " " || nextChar == "\n" || nextChar == "\"" || nextChar == "\u{201D}" {
                    return i..<nextIndex
                }
            }

            // Period: only split if next char is uppercase (avoids Dr., 3.14, U.S.)
            if char == "." {
                if nextChar == " " || nextChar == "\n" {
                    // Check if the char after the spaces and line breaks (a paragraph break is several) is uppercase
                    if let charAfter = buffer[nextIndex...].first(where: { !$0.isWhitespace }), charAfter.isUppercase {
                        return i..<nextIndex
                    }
                    // Also split on period + quote
                } else if nextChar == "\"" || nextChar == "\u{201D}" {
                    return i..<nextIndex
                }
            }

            // Secondary boundaries: : and ; (clause boundaries)
            if char == ":" || char == ";" {
                if nextChar == " " || nextChar == "\n" {
                    return i..<nextIndex
                }
            }
        }
        return nil
    }

    /// Force a split at the nearest word boundary when buffer is too long.
    private func forceSplitAtWordBoundary() {
        // Find last space before maxChars
        var splitIndex = buffer.startIndex
        for i in buffer.indices {
            if buffer.distance(from: buffer.startIndex, to: i) >= maxChars { break }
            if buffer[i] == " " {
                splitIndex = i
            }
        }

        // No space (CJK / unspaced text): split on a Character boundary at maxChars.
        if splitIndex == buffer.startIndex {
            let cut = buffer.index(buffer.startIndex, offsetBy: maxChars)
            let sentence = String(buffer[buffer.startIndex..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { emit(sentence) }
            buffer = String(buffer[cut...])
            return
        }

        // If we found a space to split on
        if splitIndex > buffer.startIndex {
            let sentence = String(buffer[buffer.startIndex..<splitIndex])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty {
                emit(sentence)
            }

            let nextIndex = buffer.index(after: splitIndex)
            if nextIndex < buffer.endIndex {
                buffer = String(buffer[nextIndex...])
            } else {
                buffer = ""
            }
        }
    }
}
