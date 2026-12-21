import Foundation

/// Byte-accurate streaming UTF-8 decoder (A03). llama.cpp token pieces are raw bytes and a multi-byte
/// scalar (an emoji, `’`, CJK) is routinely split across tokens, so decoding each piece on its own
/// loses or corrupts glyphs. This holds an incomplete trailing sequence until the rest arrives and
/// emits only complete scalars. Each maximal invalid subpart becomes exactly one U+FFFD (same rule as
/// the Unicode standard / `String(decoding:as:)`).
struct Utf8StreamDecoder {
    private var pending: [UInt8] = []

    /// Number of U+FFFD substitutions emitted so far (diagnostics).
    private(set) var replacementCount = 0

    var hasPending: Bool { !pending.isEmpty }

    private enum Step {
        case scalar(UInt32, Int)
        case incomplete
        case invalid(Int)
    }

    private static func step(_ b: [UInt8], _ i: Int) -> Step {
        let lead = b[i]
        let need: Int
        var lo2: UInt8 = 0x80, hi2: UInt8 = 0xBF
        var value: UInt32
        switch lead {
        case 0x00...0x7F: return .scalar(UInt32(lead), 1)
        case 0xC2...0xDF: need = 2; value = UInt32(lead & 0x1F)
        case 0xE0...0xEF:
            need = 3; value = UInt32(lead & 0x0F)
            if lead == 0xE0 { lo2 = 0xA0 } else if lead == 0xED { hi2 = 0x9F }
        case 0xF0...0xF4:
            need = 4; value = UInt32(lead & 0x07)
            if lead == 0xF0 { lo2 = 0x90 } else if lead == 0xF4 { hi2 = 0x8F }
        default: return .invalid(1)
        }
        for k in 1..<need {
            guard i + k < b.count else { return .incomplete }
            let c = b[i + k]
            let (lo, hi) = k == 1 ? (lo2, hi2) : (UInt8(0x80), UInt8(0xBF))
            guard c >= lo, c <= hi else { return .invalid(k) }
            value = (value << 6) | UInt32(c & 0x3F)
        }
        return .scalar(value, need)
    }

    /// Feed bytes; returns the text of every scalar that is now complete.
    mutating func append(_ bytes: [UInt8]) -> String {
        guard !bytes.isEmpty else { return "" }
        let data = pending.isEmpty ? bytes : pending + bytes
        pending.removeAll(keepingCapacity: true)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < data.count {
            switch Self.step(data, i) {
            case .scalar(let v, let n):
                out.append(Unicode.Scalar(v) ?? "\u{FFFD}")
                i += n
            case .incomplete:
                pending = Array(data[i...])
                i = data.count
            case .invalid(let n):
                out.append("\u{FFFD}")
                replacementCount += 1
                i += n
            }
        }
        return String(out)
    }

    /// End of stream: a trailing partial sequence becomes a single U+FFFD.
    mutating func flush() -> String {
        guard !pending.isEmpty else { return "" }
        pending.removeAll()
        replacementCount += 1
        return "\u{FFFD}"
    }

    mutating func reset() { pending.removeAll() }

    /// Decode `bytes` fed in cycling chunk sizes (harness `token_stream_test`, tests).
    static func decode(_ bytes: [UInt8], chunking: [Int]) -> (text: String, replacements: Int, chunks: Int) {
        var dec = Utf8StreamDecoder()
        var out = ""
        var i = 0, k = 0, chunks = 0
        let sizes = chunking.filter { $0 > 0 }
        while i < bytes.count {
            let n = sizes.isEmpty ? bytes.count : sizes[k % sizes.count]
            k += 1
            let end = min(bytes.count, i + n)
            out += dec.append(Array(bytes[i..<end]))
            chunks += 1
            i = end
        }
        out += dec.flush()
        return (out, dec.replacementCount, chunks)
    }
}

/// Normalises assistant text for PocketTTS (A03): the transcript/UI keep the original glyphs, only the
/// TTS input is simplified. Accents are kept; punctuation PocketTTS may not handle is mapped to ASCII,
/// emoji and markdown emphasis are dropped.
enum TTSText {
    static func normalize(_ rawText: String) -> String {
        // M03: `*stage directions*` are never spoken (the transcript keeps them).
        let text = rawText.contains("*") ? ActionSpanFilter.strip(rawText) : rawText
        var out = String.UnicodeScalarView()
        for s in text.unicodeScalars {
            switch s.value {
            case 0x2018, 0x2019, 0x201A, 0x201B, 0x2032, 0x02BC: out.append("'")
            case 0x201C, 0x201D, 0x201E, 0x201F, 0x2033: out.append("\"")
            case 0x2013, 0x2014, 0x2015, 0x2212: out.append("-")
            case 0x2026: out.append(contentsOf: "...".unicodeScalars)
            case 0x00A0, 0x2007, 0x202F, 0x2009, 0x200A: out.append(" ")
            case 0x200B, 0x200C, 0x200D, 0xFE0E, 0xFE0F, 0x20E3, 0x2060, 0xFEFF: continue
            case 0x2A, 0x60: continue   // markdown emphasis * and `
            default:
                if isEmoji(s) { continue }
                out.append(s)
            }
        }
        var str = String(out)
        // Angle-bracket mood form `<mood:x>` (and a cut `<mood...`) is never spoken either.
        if str.contains("<") {
            str = str.replacingOccurrences(of: #"<\s*mood[^>]*>"#, with: "", options: [.regularExpression, .caseInsensitive])
            str = str.replacingOccurrences(of: #"<\s*(m|mo|moo|mood[^>]*)?$"#, with: "", options: [.regularExpression, .caseInsensitive])
        }
        // R2/M02: tags are never spoken. Remove `[mood...]` spans, a trailing partial tag (`[mood:ha`, `[m`), and
        // bare `[word]` mood names; any other bracketed text keeps its words and loses only the bracket characters.
        if str.contains("[") || str.contains("]") {
            str = str.replacingOccurrences(of: #"\[\s*mood[^\]]*\]"#, with: "", options: [.regularExpression, .caseInsensitive])
            str = str.replacingOccurrences(of: #"\[\s*(m|mo|moo|mood[^\]]*)?$"#, with: "", options: [.regularExpression, .caseInsensitive])
            if let re = try? NSRegularExpression(pattern: #"\[([A-Za-z_ -]{1,24})\]"#) {
                let ns = str as NSString
                for m in re.matches(in: str, range: NSRange(location: 0, length: ns.length)).reversed()
                where Mood.resolveBare(ns.substring(with: m.range(at: 1))) != nil {
                    str = (str as NSString).replacingCharacters(in: m.range, with: "")
                }
            }
            str = str.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        }
        while str.contains("  ") { str = str.replacingOccurrences(of: "  ", with: " ") }
        // Stripped emoji leave "word !" gaps: close up space before punctuation.
        for p in [" !", " ?", " .", " ,", " ;", " :"] {
            str = str.replacingOccurrences(of: p, with: String(p.last!))
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isEmoji(_ s: Unicode.Scalar) -> Bool {
        let p = s.properties
        if p.isEmojiPresentation { return true }
        // Text-default emoji (e.g. U+2764) but not digits/#/* which are also `isEmoji`.
        return p.isEmoji && s.value > 0x2000 && s.value != 0x2122 && s.value != 0x2139
    }
}
