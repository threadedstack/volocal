import Foundation

/// Cuts an article's text into passages (knowledge search plan, section 4, "Passages"). Whole sentences only. This is the Swift copy of
/// `split_passages` in `scripts/knowledge/build-pack.py`; both are held to `VolocalTests/Resources/passage-fixture.json`. Its rules:
///  * Whitespace is a Unicode "Zs" character or one of \t \n \r \x0b \x0c. A word is a run of non-whitespace.
///  * The text is cut into lines at \n and \r. A line break always ends a sentence.
///  * A sentence ends at a run of `. ! ?`, followed by closing marks, when whitespace follows and the next character starts a sentence
///    (a letter of category Lu, an ASCII digit, or one of an opening mark). A single `.` does not end a sentence after an abbreviation.
///  * Each sentence has its whitespace runs collapsed to one space.
///  * Sentences are added to a passage; once it holds at least 20 words it is closed. A sentence that would take a passage under 20 words
///    past 55 closes that passage first. A sentence over 55 words is a passage of its own.
///  * A passage that closes under 20 words is joined to the one before it when the two together are at most 55 words.
enum PassageSplitter {
    static let minWords = 20
    static let maxWords = 55

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "mt", "vs", "fig", "approx", "inc", "ltd", "co", "corp",
        "gen", "col", "lt", "capt", "sgt", "rev", "hon", "gov", "sen", "rep", "dept", "est", "ca", "cf", "al"]
    private static let terminators: Set<Unicode.Scalar> = [".", "!", "?"]
    private static let closers: Set<Unicode.Scalar> = ["\"", "'", "\u{201D}", "\u{2019}", ")", "]"]
    private static let openers: Set<Unicode.Scalar> = ["\"", "\u{201C}", "\u{2018}", "'", "(", "["]

    private static func isWS(_ c: Unicode.Scalar) -> Bool {
        c == "\t" || c == "\n" || c == "\r" || c == "\u{0B}" || c == "\u{0C}" || c.properties.generalCategory == .spaceSeparator
    }
    private static func isStripSpace(_ c: Unicode.Scalar) -> Bool {
        isWS(c) || (c.value >= 0x1C && c.value <= 0x1F) || c.value == 0x85 || c.value == 0x2028 || c.value == 0x2029
    }
    private static func isAlnum(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    /// The words of a text: runs of non-whitespace.
    static func words(_ text: String) -> [String] {
        var out: [String] = [], cur = String.UnicodeScalarView()
        for c in text.unicodeScalars {
            if isWS(c) { if !cur.isEmpty { out.append(String(cur)); cur = .init() } } else { cur.append(c) }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }
    static func wordCount(_ text: String) -> Int { words(text).count }
    private static func collapse(_ text: String) -> String { words(text).joined(separator: " ") }

    private static func startsSentence(_ c: Unicode.Scalar) -> Bool {
        c.properties.generalCategory == .uppercaseLetter || (c.value >= 48 && c.value <= 57) || openers.contains(c)
    }

    private static func isAbbreviation(_ line: [Unicode.Scalar], _ i: Int) -> Bool {
        var a = i
        while a > 0 && !isWS(line[a - 1]) { a -= 1 }
        var k = a
        while k < i && !isAlnum(line[k]) { k += 1 }
        let tok = String(String.UnicodeScalarView(line[k..<i])).lowercased()
        if tok.isEmpty { return false }
        if abbreviations.contains(tok) { return true }
        return tok.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { p in
            let u = Array(p.unicodeScalars); return u.count == 1 && u[0].value >= 97 && u[0].value <= 122
        }
    }

    private static func splitSentences(_ line: [Unicode.Scalar]) -> [[Unicode.Scalar]] {
        var out: [[Unicode.Scalar]] = [], start = 0, i = 0
        let n = line.count
        while i < n {
            guard terminators.contains(line[i]) else { i += 1; continue }
            var j = i
            while j + 1 < n && terminators.contains(line[j + 1]) { j += 1 }
            var k = j
            while k + 1 < n && closers.contains(line[k + 1]) { k += 1 }
            if k + 1 < n && isWS(line[k + 1]) {
                var m = k + 1
                while m < n && isWS(line[m]) { m += 1 }
                if m < n && startsSentence(line[m]) && !(i == j && line[i] == "." && isAbbreviation(line, i)) {
                    out.append(Array(line[start...k])); start = m; i = m
                    continue
                }
            }
            i = j + 1
        }
        out.append(Array(line[start...]))
        return out
    }

    /// The sentences of a text, whitespace collapsed, in order.
    static func sentences(_ text: String) -> [String] {
        var out: [String] = []
        var line: [Unicode.Scalar] = []
        func end() {
            // A line of nothing but white space (Python's `str.strip()`, which also counts \x1c-\x1f, \x85, U+2028 and U+2029) is dropped.
            if !line.isEmpty && !line.allSatisfy(isStripSpace) { for s in splitSentences(line) { let c = collapse(String(String.UnicodeScalarView(s))); if !c.isEmpty { out.append(c) } } }
            line = []
        }
        for c in text.unicodeScalars { if c == "\n" || c == "\r" { end() } else { line.append(c) } }
        end()
        return out
    }

    /// The passages of `text`, in order. A passage under 20 or over 55 words is still returned (the caller leaves it out of results).
    static func passages(_ text: String) -> [String] {
        var passages: [(text: String, count: Int)] = []
        func close(_ cur: [String], _ count: Int) {
            let joined = cur.joined(separator: " ")
            if count < minWords, let last = passages.last, last.count + count <= maxWords {
                passages[passages.count - 1] = (last.text + " " + joined, last.count + count)
            } else { passages.append((joined, count)) }
        }
        var cur: [String] = [], count = 0
        for s in sentences(text) {
            let w = wordCount(s)
            if !cur.isEmpty && count + w > maxWords { close(cur, count); cur = []; count = 0 }
            cur.append(s); count += w
            if count >= minWords { close(cur, count); cur = []; count = 0 }
        }
        if !cur.isEmpty { close(cur, count) }
        return passages.map(\.text)
    }
}
