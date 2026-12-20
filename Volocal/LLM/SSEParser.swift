import Foundation

/// One dispatched Server-Sent Event (only the `data` field matters for OpenAI-style streams).
struct SSEEvent: Equatable, Sendable {
    /// The `data` lines of the event joined with `\n`.
    var data: String
}

/// Byte-level Server-Sent Events parser (R01). Written by hand because `URLSession.AsyncBytes.lines` drops the
/// empty lines that delimit events. Handles LF, CRLF and bare CR line ends (a CR and its LF may arrive in
/// different chunks), a leading UTF-8 BOM, multi-line `data`, `:` comment/keepalive lines, and fields without a
/// space after the colon. Bytes are split on the ASCII line ends only, so a multi-byte character split across
/// chunks is never corrupted (UTF-8 continuation bytes are all >= 0x80).
///
/// An event is dispatched at its blank line. At end of stream (`finish()`) a trailing partial line is flushed
/// as a line and a pending event that has data is dispatched, so a server that ends `data: [DONE]` without the
/// final blank line is still understood.
struct SSEParser: Sendable {
    /// A single line longer than this is discarded (a runaway or hostile server must not grow memory without bound).
    static let maxLineBytes = 4 * 1024 * 1024

    private var line: [UInt8] = []
    private var dataLines: [String] = []
    private var sawCR = false
    private var atStart = true
    private var overflowed = false
    /// Lines dropped for exceeding `maxLineBytes`.
    private(set) var droppedLines = 0
    private let maxLine: Int

    init(maxLineBytes: Int = SSEParser.maxLineBytes) { maxLine = maxLineBytes }

    /// Feeds a chunk of the response body; returns the events completed by it.
    mutating func feed<S: Sequence>(_ bytes: S) -> [SSEEvent] where S.Element == UInt8 {
        var out: [SSEEvent] = []
        for b in bytes {
            if sawCR {
                sawCR = false
                if b == 0x0A { continue }       // the LF of a CRLF whose CR already ended the line
            }
            switch b {
            case 0x0A: endLine(&out)
            case 0x0D: sawCR = true; endLine(&out)
            default:
                if line.count >= maxLine { overflowed = true } else { line.append(b) }
            }
        }
        return out
    }

    /// End of stream: flushes a trailing partial line and a pending event that has data.
    mutating func finish() -> [SSEEvent] {
        var out: [SSEEvent] = []
        if !line.isEmpty || overflowed { endLine(&out) }
        if !dataLines.isEmpty { out.append(SSEEvent(data: dataLines.joined(separator: "\n"))); dataLines = [] }
        sawCR = false
        return out
    }

    private mutating func endLine(_ out: inout [SSEEvent]) {
        defer { line.removeAll(keepingCapacity: true); overflowed = false }
        if overflowed { droppedLines += 1; return }
        var bytes = line[...]
        if atStart {
            atStart = false
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        }
        if bytes.isEmpty {
            // Blank line: dispatch the event, if it has data.
            if !dataLines.isEmpty { out.append(SSEEvent(data: dataLines.joined(separator: "\n"))); dataLines = [] }
            return
        }
        if bytes.first == 0x3A { return }       // ":" comment / keepalive
        let text = String(decoding: bytes, as: UTF8.self)
        let field: Substring, value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            var v = text[text.index(after: colon)...]
            if v.first == " " { v = v.dropFirst() }
            value = v
        } else {
            field = text[...]; value = ""
        }
        if field == "data" { dataLines.append(String(value)) }
        // `event`, `id`, `retry` carry nothing the OpenAI stream needs.
    }

    /// Convenience for tests: parse a whole body split into chunks of the given sizes (cycled).
    static func parse(_ bytes: [UInt8], chunking: [Int] = [Int.max]) -> [SSEEvent] {
        var p = SSEParser()
        var out: [SSEEvent] = []
        var i = 0, k = 0
        let sizes = chunking.isEmpty ? [Int.max] : chunking
        while i < bytes.count {
            let n = max(1, sizes[k % sizes.count]); k += 1
            let end = n >= bytes.count - i ? bytes.count : i + n
            out += p.feed(bytes[i..<end])
            i = end
        }
        return out + p.finish()
    }
}
