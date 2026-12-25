import Foundation

private let logger = VLog.logger("mood")

/// One parsed unit of the assistant stream: speakable text or a mood change (decision 2: moods never pass
/// through `SentenceBuffer`).
enum ParsedChunk: Equatable {
    case text(String)
    case mood(Mood, intensity: Int)
}

/// Streaming parser that strips `[mood:x:n]` tags out of the token stream (M02).
///
/// - Start of turn: holds ONLY while the buffered text is whitespace or a prefix of a tag, and releases at the
///   first character that cannot belong to one (no speech delay). No tag -> `.mood(.neutral, 2)` + text intact.
/// - Mid stream: a `[` (or `(`, `*` wrapper) is held only while it can still become a tag; otherwise it is
///   released as text at once. A `[mood` run is held for at most `maxHold + 1` (41) characters: the 42nd character decides (closer: tag, `[`: dropped, anything else: `overlongTag`).
/// - `[mood ...]` / `(mood ...)` / `<mood ...>` spans are always consumed (invalid value -> closest mood or neutral); a bare
///   `[word]` is consumed only on an EXACT canonical name or alias (`Mood.resolveExact`).
/// - Whitespace: text is preserved byte for byte, except around a removed tag: the whitespace is collapsed into ONE
///   separator (the whitespace before the tag, else after it) that is kept only when text continues on both sides,
///   so joining `.text` chunks never fuses words. Whitespace-only holds are capped at `maxWS` characters.
/// - An unterminated tag at end of stream (or cut by maxTokens) is dropped and logged, never spoken. A `[mood:` run that
///   passes `maxHold` without `]` is consumed up to its mood name (`overlongTag`) and the prose after it is spoken.
struct MoodTagParser {
    static let maxHold = 40
    static let maxWS = 64

    private var pending: [Character] = []
    private var heldWS: [Character] = []        // trailing whitespace not yet known to be adjacent to a tag
    private var startPhase: Bool
    private var skipLeading = false              // just consumed a tag: drop following whitespace
    private var sep: [Character] = []            // boundary whitespace kept between text runs on either side of a tag
    private var hasText = false                  // non-whitespace text already emitted this turn
    private var strayCloser = false              // an overlong `[mood:` opener was consumed: its `]` may still arrive and is dropped, never spoken

    init(expectTag: Bool = true, prefilled: String? = nil) {
        startPhase = expectTag
        if expectTag, let p = prefilled { pending = Array(p) }
    }

    /// Re-arms for a new turn or a continuation. `expectTag: false` (R02 continue) injects no neutral mood
    /// and drops any partial tag. `prefilled` is text the local backend already put in the assistant turn
    /// (e.g. `"[mood:"`), which the model continues.
    mutating func resetForNewTurn(expectTag: Bool, prefilled: String? = nil) {
        pending = []; heldWS = []; skipLeading = false; sep = []; hasText = false; strayCloser = false
        startPhase = expectTag
        if expectTag, let p = prefilled { pending = Array(p) }
    }

    mutating func feed(_ s: String) -> [ParsedChunk] {
        pending.append(contentsOf: s)
        return drain(final: false)
    }

    mutating func finish() -> [ParsedChunk] {
        drain(final: true)
    }

    /// `finish()` for text that will be spoken: a `[` that is the very last character of the stream is a tag the model
    /// began and never wrote (EOG / maxTokens right after the bracket), so it is dropped instead of spoken. (`finish()`
    /// itself keeps it as text: a lone trailing bracket is ordinary punctuation to the scanner.)
    mutating func finishForSpeech() -> [ParsedChunk] {
        var out = finish()
        if case .text(let t)? = out.last, t.last == "[" {
            let kept = String(t.dropLast()).replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            out.removeLast()
            if !kept.isEmpty { out.append(.text(kept)) }
        }
        return out
    }

    // MARK: - Scanner

    private enum Match {
        case none                                   // not a tag: first character is plain text
        case partial                                // could still become a tag; need more input
        case full(length: Int, mood: Mood, intensity: Int)
        case overlong(length: Int, mood: Mood, intensity: Int)   // `[mood:` past maxHold with no `]`: the opener (and a leading mood name) is the tag, the rest is prose
        case dropped(length: Int)                   // `[mood` run that can never close: discard
        case note(length: Int)                      // `[continuing...]` model-invented stage note: consumed, no mood change
    }

    private mutating func drain(final: Bool) -> [ParsedChunk] {
        var out: [ParsedChunk] = []
        var text = ""
        // Whitespace before a removed tag becomes the separator candidate (only when text precedes it).
        func noteTagBoundary() {
            if hasText, sep.isEmpty, !heldWS.isEmpty { sep = heldWS }
            heldWS = []
        }
        func flushText() { if !text.isEmpty { out.append(.text(text)); text = "" } }

        var i = 0
        loop: while i < pending.count {
            let c = pending[i]
            if skipLeading {
                if c.isWhitespace {
                    if hasText, sep.isEmpty { sep.append(c) }
                    i += 1; continue
                }
                skipLeading = false
            }
            if c.isWhitespace {
                heldWS.append(c); i += 1
                if heldWS.count > Self.maxWS {   // endless blank tokens: release neutral + the whitespace
                    if startPhase {
                        flushText()
                        out.append(.mood(.neutral, intensity: 2))
                        startPhase = false
                        logger.info("[mood.parse] whitespace cap -> neutral")
                    }
                    text.append(contentsOf: heldWS); heldWS = []
                }
                continue
            }

            if c == "[" || c == "(" || c == "*" || c == "<" {
                switch match(from: i, final: final) {
                case .partial:
                    break loop
                case let .full(len, mood, intensity):
                    noteTagBoundary()
                    flushText()
                    out.append(.mood(mood, intensity: intensity))
                    startPhase = false
                    skipLeading = true
                    i += len
                    continue loop
                case let .overlong(len, mood, intensity):
                    noteTagBoundary()
                    flushText()
                    out.append(.mood(mood, intensity: intensity))
                    startPhase = false
                    skipLeading = true
                    strayCloser = true
                    logger.info("[mood.parse] overlong tag opener consumed chars=\(len)")
                    i += len
                    continue loop
                case let .note(len):
                    noteTagBoundary()
                    logger.info("[mood.parse] stage note consumed chars=\(len)")
                    skipLeading = true
                    i += len
                    continue loop
                case let .dropped(len):
                    noteTagBoundary()
                    logger.info("[mood.parse] dropped unterminated tag chars=\(len)")
                    i += len
                    continue loop
                case .none:
                    break
                }
            }
            // Plain character.
            if strayCloser {
                if c == "]" { strayCloser = false; i += 1; continue }   // the closer of the overlong tag, arriving late
                if c == "[" { strayCloser = false }
            }
            if startPhase {
                flushText()
                out.append(.mood(.neutral, intensity: 2))
                startPhase = false
                logger.info("[mood.parse] no start tag -> neutral")
            }
            if !sep.isEmpty { text.append(contentsOf: sep); sep = [] }
            if !heldWS.isEmpty { text.append(contentsOf: heldWS); heldWS = [] }
            text.append(c)
            hasText = true
            i += 1
        }
        pending.removeFirst(i)
        flushText()

        if final {
            // Anything left is a partial tag that never closed (match() returns .dropped/.none when final; a lone trailing `[`/`(` is text),
            // so only whitespace can remain. It is trailing text: keep it exactly unless a tag was dropped.
            if startPhase {
                out.append(.mood(.neutral, intensity: 2))
                startPhase = false
            }
            if !heldWS.isEmpty, !skipLeading { out.append(.text(String(heldWS))) }
            heldWS = []; sep = []; pending = []
        }
        return out
    }

    /// Classifies the candidate starting at `pending[start]`.
    private func match(from start: Int, final: Bool) -> Match {
        let n = pending.count
        var i = start
        var stars = 0
        while i < n, pending[i] == "*" { stars += 1; i += 1 }
        if stars > 4 { return .none }
        if i >= n { return final ? .none : .partial }
        let open = pending[i]
        guard open == "[" || open == "(" || open == "<" else { return .none }
        let close: Character = open == "[" ? "]" : (open == "<" ? ">" : ")")
        i += 1
        while i < n, pending[i] == " " { i += 1 }
        if i >= n { return final ? .none : .partial }

        // Does the word that follows start with "mood"?
        let kw = Array("mood")
        var k = 0
        while k < kw.count, i + k < n, pending[i + k].lowercased() == String(kw[k]) { k += 1 }
        if k < kw.count {
            if i + k >= n {   // ran out of input while still a prefix of "mood"
                // Policy: a cut `[m`/`[mo`/`[moo` is a truncated tag and is dropped; a cut `(m`/`(mo` is ordinary text.
                if final { return open == "[" ? .dropped(length: n - start) : .none }
                return .partial
            }
            // Not "mood": a bare `[word]` may still be an exact mood or alias.
            return bareWord(from: i, open: open, close: close, start: start, stars: stars, final: final)
        }
        // "mood" followed by a letter ("moody") is ordinary text.
        let afterKw = i + kw.count
        if afterKw < n, pending[afterKw].isLetter { return .none }

        // Mood tag: scan to the closer within the hold limit.
        var j = afterKw
        while j < n {
            let ch = pending[j]
            if ch == close { break }
            if ch == "[" {   // a new tag opens inside: the earlier one can never close
                return .dropped(length: j - start)
            }
            if j - start > Self.maxHold { return overlongTag(afterKeyword: afterKw, start: start, open: open) }
            j += 1
        }
        if j >= n {
            if final { return .dropped(length: n - start) }
            return n - start > Self.maxHold + 1 ? overlongTag(afterKeyword: afterKw, start: start, open: open) : .partial
        }
        let inner = String(pending[afterKw..<j])
        let (mood, intensity) = Self.parseInner(inner)
        guard let len = closeLength(tagEnd: j, start: start, stars: stars, final: final) else { return .partial }
        return .full(length: len, mood: mood, intensity: intensity)
    }

    /// A `[mood:` run that passed `maxHold` without a closer: the model wrote its tag and went on in prose
    /// (`[mood: Relieved, feeling a sense of relief ...`). The opener, a leading exact mood name (else neutral), an optional
    /// `:N` intensity and one `,`/`;` are the tag; the prose after it is spoken, and a late `]` is dropped (`strayCloser`).
    /// Only the `[` form: the junk after `[mood:` is never spoken as a bracket or keyword.
    private func overlongTag(afterKeyword: Int, start: Int, open: Character) -> Match {
        guard open == "[" else { return .none }
        let n = pending.count
        var i = afterKeyword
        while i < n, pending[i] == ":" || pending[i] == "=" || pending[i] == " " { i += 1 }
        let wordStart = i
        while i < n, pending[i].isLetter || pending[i] == "_" || pending[i] == "-" { i += 1 }
        guard i > wordStart, i < n, let mood = Mood.resolveExact(String(pending[wordStart..<i])) else {
            return .overlong(length: wordStart - start, mood: .neutral, intensity: 2)
        }
        var intensity = 2
        if pending[i] == ":" {
            var d = i + 1
            while d < n, pending[d].isNumber { d += 1 }
            if d > i + 1, d < n { intensity = min(3, max(1, Int(String(pending[(i + 1)..<d])) ?? 2)); i = d }
        }
        if pending[i] == "," || pending[i] == ";" { i += 1 }
        return .overlong(length: i - start, mood: mood, intensity: intensity)
    }

    private func bareWord(from wordStart: Int, open: Character, close: Character, start: Int, stars: Int, final: Bool) -> Match {
        guard open == "[" else { return .none }
        let n = pending.count
        // At the very start of a turn a model that ignored the exact format often writes `[neutral: attentive]` or
        // `[neutral curious]`: a leading bracket whose FIRST word is a mood is a mood tag (the rest is a note).
        // Everywhere else only an exact `[word]` counts, so ordinary bracketed text is never swallowed.
        let compound = startPhase
        var j = wordStart
        var seenColon = false   // mid-stream `[feelings: mischievous, playful]`: a list is allowed after the colon
        while j < n {
            let ch = pending[j]
            if ch == close { break }
            let simple = ch.isLetter || ch == "_" || ch == "-" || ch == " "
            let colonForm = ch == ":" || ch.isNumber   // mid-stream `[x:mood:n]`, validated below
            let list = (compound || seenColon) && (ch == "," || ch == ";")
            let ellipsis = !compound && (ch == "." || ch == "\u{2026}")   // `[continuing...]`
            guard simple || colonForm || list || ellipsis || (compound && ch == ".") else { return .none }
            if ch == ":" { seenColon = true }
            if j - wordStart > (compound || seenColon ? Self.maxHold : 24) { return .none }
            j += 1
        }
        if !compound {
            // Mid stream a model sometimes invents a tag word (`[whisper:excited:4]`): `[word:<exact mood>(:N)]`
            // is an unmistakable tag attempt, so it is consumed (never spoken). Anything else stays text.
            let raw = String(pending[wordStart..<j])
            // A model-invented stage note `[continuing...]` / `[pause…]`: letters/spaces then an ellipsis. Never spoken.
            if j < n, Self.isEllipsisNote(raw) {
                guard let len = closeLength(tagEnd: j, start: start, stars: stars, final: final) else { return .partial }
                return .note(length: len)
            }
            if raw.contains(":") || raw.contains(where: \.isNumber) {
                let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                let typing = j >= n   // buffer ends inside the candidate: fields may still be empty
                let letters: (String) -> Bool = { !$0.contains(where: \.isNumber) }
                var shapeOK = (2...3).contains(parts.count) && !parts[0].isEmpty && letters(parts[0]) && letters(parts[1])
                    && (parts.count < 3 || parts[2].allSatisfy(\.isNumber))
                if !typing { shapeOK = shapeOK && !parts[1].isEmpty }
                if !shapeOK { return .none }
                if typing { return final ? .none : .partial }
                // The value may be a list (`[feelings: mischievous, playful]`): the first exact mood in it wins.
                let named = parts[1].split(whereSeparator: { $0 == "," || $0 == ";" })
                    .lazy.compactMap { Mood.resolveBare($0.trimmingCharacters(in: .whitespaces)) }.first
                guard let named else { return .none }
                guard let len = closeLength(tagEnd: j, start: start, stars: stars, final: final) else { return .partial }
                let intensity = parts.count == 3 ? min(3, max(1, Int(parts[2]) ?? 2)) : 2
                logger.info("[mood.parse] foreign-word tag consumed word=\(parts[0])")
                return .full(length: len, mood: named, intensity: intensity)
            }
        }
        let content = String(pending[wordStart..<j]).trimmingCharacters(in: .whitespaces)
        let word: String
        let hasDetail: Bool
        if compound, let sepIdx = content.firstIndex(where: { $0 == ":" || $0 == "," || $0 == ";" || $0 == " " || $0 == "." }) {
            word = String(content[..<sepIdx]); hasDetail = true
        } else { word = content; hasDetail = false }
        if j >= n {
            if final { return .none }
            // Hold only while what we have can still become a tag.
            if hasDetail { return Mood.resolveBare(word) != nil ? .partial : .none }
            if Mood.isExactPrefix(word.lowercased()) { return .partial }
            // `[whisper` / `[New tag` may still become `[whisper:excited:4]` / `[New tag:joyful:3]` (see above): hold a
            // short letters-only run (spaces allowed, the 24-char scan limit above bounds it) until a colon or closer arrives.
            return !compound && !word.isEmpty && word.allSatisfy({ $0.isLetter || $0 == "_" || $0 == "-" || $0 == " " || $0 == "." || $0 == "\u{2026}" }) ? .partial : .none
        }
        guard let m = Mood.resolveBare(word) else { return .none }
        guard let len = closeLength(tagEnd: j, start: start, stars: stars, final: final) else { return .partial }
        logger.info("[mood.parse] bare tag consumed word=\(word) detail=\(hasDetail)")
        return .full(length: len, mood: m, intensity: 2)
    }

    /// Total length of the tag including a closing `*` wrapper. The closing stars are consumed only when their run
    /// is exactly as long as the opening run (`**[mood:x]**`), so `**[mood:x]*bold*` keeps its italic `*`.
    /// Returns nil while the run touches the end of the buffer and could still grow.
    private func closeLength(tagEnd j: Int, start: Int, stars: Int, final: Bool) -> Int? {
        let base = j - start + 1
        guard stars > 0 else { return base }
        var r = 0
        while start + base + r < pending.count, pending[start + base + r] == "*" { r += 1 }
        if start + base + r >= pending.count, !final, r <= stars { return nil }
        return r == stars ? base + r : base
    }

    static func isEllipsisNote(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespaces)
        var body = Substring(t)
        if body.hasSuffix("\u{2026}") { body = body.dropLast() }
        else if body.hasSuffix("...") { body = body.dropLast(3) }
        else { return false }
        let b = body.trimmingCharacters(in: .whitespaces)
        return b.allSatisfy { $0.isLetter || $0 == " " || $0 == "-" } && (b.isEmpty || b.contains(where: \.isLetter))
    }

    /// `inner` is everything after the word "mood" up to the closer, e.g. `:happy:3`, `=sad`, ` very happy`, `:`.
    static func parseInner(_ inner: String) -> (Mood, Int) {
        var s = inner.trimmingCharacters(in: CharacterSet(charactersIn: ":= \t"))
        var intensity = 2
        // Trailing `:N` / ` N` / `,N` intensity.
        if let r = s.range(of: #"[:,\s]+(\d+)$"#, options: .regularExpression) {
            let digits = s[r].filter(\.isNumber)
            intensity = min(3, max(1, Int(digits) ?? 2))
            s.removeSubrange(r)
        } else if s.allSatisfy(\.isNumber), !s.isEmpty {
            intensity = min(3, max(1, Int(s) ?? 2)); s = ""
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: ":= \t"))
        return (s.isEmpty ? .neutral : Mood.resolve(s), intensity)
    }
}
