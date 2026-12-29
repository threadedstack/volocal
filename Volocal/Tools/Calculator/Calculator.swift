import Foundation

/// The calculator behind `calculate`: a port of the training agent's reference calculator (issue 1), with the same reading rules,
/// the same exact fractions (`Fraction`), the same float steps (`power`, `sqrt`, `exact_or_float`) and the same `show`.
/// It computes with whole numbers of any size (`CalcInt`); the only limits are the ones that keep any input from crashing the
/// app or keeping it busy: a number past `maxBits`, a nesting past `maxDepth`, and a work budget. Each ends as `number too large`
/// or `could not read the expression`, as the reference does for its own limits.
enum Calculator {
    static let couldNotRead = "could not read the expression"
    static let divideByZero = "cannot divide by zero"
    static let noRealAnswer = "no real answer"
    static let tooLarge = "number too large"

    struct Failure: Error { let text: String }

    static let maxBits = 131072
    static let maxDepth = 1000
    static let workBudget = 100_000_000
    private static let day = 1440

    /// The line the model gets back: `{"result": "56"}` or `{"error": "..."}` (the spacing of Python's `json.dumps`).
    static func line(_ expression: String) -> String {
        do { return "{\"result\": \"" + (try evaluate(expression)) + "\"}" }
        catch let f as Failure { return "{\"error\": \"" + f.text + "\"}" }
        catch { return "{\"error\": \"" + couldNotRead + "\"}" }
    }

    /// Works the expression out on a thread with a large stack, so a deep nesting never reaches the end of the stack.
    static func evaluate(_ expression: String) throws -> String {
        final class Box: @unchecked Sendable { var out: Result<String, Failure>? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let t = Thread {
            do { box.out = .success(try Engine().calculate(expression)) }
            catch let f as Failure { box.out = .failure(f) }
            catch { box.out = .failure(Failure(text: couldNotRead)) }
            done.signal()
        }
        t.stackSize = 64 << 20
        t.start()
        done.wait()
        return try (box.out ?? .failure(Failure(text: couldNotRead))).get()
    }

    // MARK: values

    /// An exact fraction, reduced, with a positive denominator.
    struct Q {
        var n: CalcInt
        var d: CalcInt
        var isInt: Bool { d.isOne }
        var isZero: Bool { n.isZero }
        var isNeg: Bool { n.neg }
    }

    enum Val {
        case num(Q)
        case clock(Int)     // minutes after midnight
        case span(Q)        // a length of time in minutes
    }

    enum Tok {
        case clock(Int)
        case num(Q)
        case sqrt
        case sym(UInt8)
    }

    // MARK: engine

    final class Engine {
        let w = CalcMeter(Calculator.workBudget)
        var tokens: [Tok] = []
        var pos = 0
        var depth = 0

        func calculate(_ expression: String) throws -> String {
            tokens = try read(expression)
            let v = try solve()
            return try show(v)
        }

        func check() throws { if w.spent { throw Failure(text: Calculator.tooLarge) } }

        func make(_ n: CalcInt, _ d: CalcInt) throws -> Q {
            try check()
            var n = n, d = d
            if d.neg { n = n.negated; d = d.negated }
            if n.isZero { return Q(n: .zero, d: .one) }
            if !d.isOne {
                let g = CalcInt.gcd(n, d, w)
                try check()
                if !g.isOne { n = n.quotRem(g, w).q; d = d.quotRem(g, w).q }
            }
            try check()
            if n.bitWidth > Calculator.maxBits || d.bitWidth > Calculator.maxBits { throw Failure(text: Calculator.tooLarge) }
            return Q(n: n, d: d)
        }

        func qInt(_ v: Int) -> Q { Q(n: CalcInt(v), d: .one) }
        func qAdd(_ a: Q, _ b: Q) throws -> Q {
            if a.isInt && b.isInt { return try make(a.n + b.n, .one) }
            return try make(a.n.times(b.d, w) + b.n.times(a.d, w), a.d.times(b.d, w))
        }
        func qSub(_ a: Q, _ b: Q) throws -> Q { try qAdd(a, Q(n: b.n.negated, d: b.d)) }
        func qMul(_ a: Q, _ b: Q) throws -> Q { try make(a.n.times(b.n, w), a.d.times(b.d, w)) }
        func qDiv(_ a: Q, _ b: Q) throws -> Q { try make(a.n.times(b.d, w), a.d.times(b.n, w)) }
        func qNeg(_ a: Q) -> Q { Q(n: a.n.negated, d: a.d) }
        /// -1, 0, 1
        func qCmp(_ a: Q, _ b: Q) -> Int {
            if a.d == b.d { return CalcInt.compare(a.n, b.n) }
            return CalcInt.compare(a.n.times(b.d, w), b.n.times(a.d, w))
        }
        func qDouble(_ a: Q) -> Double { CalcInt.ratioToDouble(a.n, a.d, w) }

        /// `Fraction(x)` of a finite `Double`: its exact value.
        func qExact(_ x: Double) throws -> Q {
            if x == 0 { return qInt(0) }
            let a = x.magnitude
            let m = UInt64(a.significand * 4503599627370496.0)   // 2^52
            let e = Int(a.exponent) - 52
            let mi = CalcInt(neg: x < 0, mag: [UInt32(truncatingIfNeeded: m), UInt32(m >> 32)])
            if e >= 0 { return try make(mi.shiftedLeft(e), .one) }
            return try make(mi, CalcInt.one.shiftedLeft(-e))
        }

        /// `exact_or_float`
        func exactOrFloat(_ x: Double) throws -> Q {
            guard x.isFinite else { throw Failure(text: Calculator.tooLarge) }
            let r = x.rounded(.toNearestOrEven)
            if abs(x - r) < 1e-12 * max(1, abs(x)) { return try make(CalcInt.fromWholeDouble(r), .one) }
            return try qExact(x)
        }

        // MARK: reading

        static func isSpace(_ s: Unicode.Scalar) -> Bool {
            switch s.value {
            case 9...13, 0x1c...0x1f, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000: return true
            default: return false
            }
        }
        /// The value of a Unicode decimal digit (`\d`), or nil.
        static func digit(_ s: Unicode.Scalar) -> Int? {
            if s.value < 128 { return s.value >= 48 && s.value <= 57 ? Int(s.value) - 48 : nil }
            guard s.properties.generalCategory == .decimalNumber, let v = s.properties.numericValue else { return nil }
            return Int(v)
        }
        static func isWord(_ s: Unicode.Scalar) -> Bool {
            if s == "_" { return true }
            if s.value < 128 { return (s.value >= 48 && s.value <= 57) || (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122) }
            switch s.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber: return true
            default: return false
            }
        }

        /// Python's `str.strip()`.
        static func strip(_ t: [Unicode.Scalar]) -> [Unicode.Scalar] {
            var a = 0, b = t.count
            while a < b && isSpace(t[a]) { a += 1 }
            while b > a && isSpace(t[b - 1]) { b -= 1 }
            return Array(t[a..<b])
        }

        /// `(?<=\d),(?=\d{3}(?!\d))` removed.
        static func dropThousands(_ t: [Unicode.Scalar]) -> [Unicode.Scalar] {
            var out: [Unicode.Scalar] = []
            out.reserveCapacity(t.count)
            for i in 0..<t.count {
                if t[i] == ",", i > 0, digit(t[i - 1]) != nil, i + 3 < t.count,
                   digit(t[i + 1]) != nil, digit(t[i + 2]) != nil, digit(t[i + 3]) != nil,
                   i + 4 >= t.count || digit(t[i + 4]) == nil { continue }
                out.append(t[i])
            }
            return out
        }

        /// One of `hours?|hrs?` (case-insensitive) starting at `i`, then a word boundary: the length, or nil.
        static func matchUnit(_ t: [Unicode.Scalar], _ i: Int, hours: Bool) -> Int? {
            // `re.I` on a str: ASCII letters fold to lower case, and `ſ` folds to `s`, `ı` and `İ` to `i`
            func lower(_ k: Int) -> UInt32? {
                guard k < t.count else { return nil }
                let v = t[k].value
                if v == 0x17F { return 115 }
                if v == 0x131 || v == 0x130 { return 105 }
                return v >= 65 && v <= 90 ? v + 32 : v
            }
            func lit(_ s: String, at i: Int) -> Int? {
                var k = i
                for c in s.unicodeScalars { guard lower(k) == c.value else { return nil }; k += 1 }
                return k
            }
            let words = hours ? ["hour", "hr"] : ["minute", "min"]
            // longest first, then the optional s, then a boundary; the shorter reading is tried when the longer fails the boundary
            for word in words {
                guard let e = lit(word, at: i) else { continue }
                for end in [e + (lower(e) == 115 ? 1 : 0), e] {
                    let boundary = end >= t.count || !isWord(t[end])
                    if boundary { return end - i }
                }
            }
            return nil
        }

        /// The substitution of the reference: a number and a unit word, `3 hours` into `(3 * 60)` or `45 minutes` into `45`.
        static func rewriteUnits(_ t: [Unicode.Scalar], hours: Bool) -> [Unicode.Scalar] {
            var out: [Unicode.Scalar] = []
            var i = 0
            while i < t.count {
                var k = i
                if digit(t[k]) != nil {
                    while k < t.count, digit(t[k]) != nil { k += 1 }
                    if k + 1 < t.count, t[k] == ".", digit(t[k + 1]) != nil {
                        var f = k + 1
                        while f < t.count, digit(t[f]) != nil { f += 1 }
                        k = f
                    }
                    let numEnd = k
                    var u = numEnd
                    while u < t.count, isSpace(t[u]) { u += 1 }
                    if let n = matchUnit(t, u, hours: hours) {
                        let num = Array(t[i..<numEnd])
                        if hours { out += Array("(".unicodeScalars) + num + Array(" * 60)".unicodeScalars) } else { out += num }
                        i = u + n
                        continue
                    }
                }
                out.append(t[i]); i += 1
            }
            return out
        }

        func read(_ expression: String) throws -> [Tok] {
            let mapped = String(expression.unicodeScalars.map { s -> Character in
                switch s { case "×": return "*"; case "÷": return "/"; case "−", "–": return "-"; default: return Character(s) }
            })
            var t = Engine.strip(Engine.dropThousands(Array(mapped.unicodeScalars)))
            var hasClock = false
            if t.count >= 4 {
                for i in 0..<(t.count - 3) where Engine.digit(t[i]) != nil && t[i + 1] == ":" && Engine.digit(t[i + 2]) != nil && Engine.digit(t[i + 3]) != nil { hasClock = true; break }
            }
            if hasClock {
                t = Engine.rewriteUnits(t, hours: true)
                t = Engine.rewriteUnits(t, hours: false)
            }
            var out: [Tok] = []
            var at = 0
            func d(_ k: Int) -> Int? { k < t.count ? Engine.digit(t[k]) : nil }
            while at < t.count {
                var p = at
                while p < t.count, Engine.isSpace(t[p]) { p += 1 }
                if p >= t.count { throw Failure(text: Calculator.couldNotRead) }
                // clock
                var clockEnd: Int?
                if let d0 = d(p) {
                    var h: Int?, colon = p
                    if let d1 = d(p + 1), p + 2 < t.count, t[p + 2] == ":" { h = d0 * 10 + d1; colon = p + 2 }
                    else if p + 1 < t.count, t[p + 1] == ":" { h = d0; colon = p + 1 }
                    if let h, let m1 = d(colon + 1), let m2 = d(colon + 2) {
                        let mins = m1 * 10 + m2
                        var q = colon + 3
                        var suffix: UInt32?
                        var s = q
                        while s < t.count, Engine.isSpace(t[s]) { s += 1 }
                        if s < t.count, "AaPp".unicodeScalars.contains(t[s]) {
                            var m = s + 1
                            if m < t.count, t[m] == "." { m += 1 }
                            if m < t.count, t[m] == "M" || t[m] == "m" {
                                m += 1
                                if m < t.count, t[m] == "." { m += 1 }
                                suffix = t[s].value; q = m
                            }
                        }
                        let pm = suffix == 80 || suffix == 112
                        if mins > 59 || h > 23 || (suffix != nil && !(1...12).contains(h)) { throw Failure(text: Calculator.couldNotRead) }
                        let hh = suffix != nil ? h % 12 + (pm ? 12 : 0) : h
                        out.append(.clock(hh * 60 + mins))
                        clockEnd = q
                    }
                }
                if let e = clockEnd { at = e; continue }
                // number
                if d(p) != nil || (p < t.count && t[p] == "." && d(p + 1) != nil) {
                    var k = p
                    var ip: [UInt8] = [], fp: [UInt8] = []
                    while let v = d(k) { ip.append(UInt8(v)); k += 1 }
                    if k < t.count, t[k] == ".", d(k + 1) != nil {
                        k += 1
                        while let v = d(k) { fp.append(UInt8(v)); k += 1 }
                    }
                    var lead = 0
                    while lead < ip.count && ip[lead] == 0 { lead += 1 }
                    let ipTrim = Array(ip[lead...])
                    if ipTrim.count + fp.count > 30000 { throw Failure(text: Calculator.tooLarge) }
                    let n = CalcInt.fromDigits(ipTrim + fp, w)
                    try check()
                    out.append(.num(try make(n, CalcInt.pow10(fp.count, w))))
                    at = k; continue
                }
                // sqrt and symbols
                if p + 3 < t.count + 0, t[p] == "s", t[p + 1] == "q", t[p + 2] == "r", t[p + 3] == "t" { out.append(.sqrt); at = p + 4; continue }
                if p < t.count, t[p].value < 128, "-+*/^%()".unicodeScalars.contains(t[p]) { out.append(.sym(UInt8(t[p].value))); at = p + 1; continue }
                throw Failure(text: Calculator.couldNotRead)
            }
            return out
        }

        // MARK: solving

        func peekSym() -> UInt8? { if pos < tokens.count, case .sym(let c) = tokens[pos] { return c }; return nil }

        func take() throws -> Tok {
            guard pos < tokens.count else { throw Failure(text: Calculator.couldNotRead) }
            pos += 1
            return tokens[pos - 1]
        }
        func takeSym(_ want: Character) throws {
            guard pos < tokens.count, case .sym(let c) = tokens[pos], c == want.asciiValue! else { throw Failure(text: Calculator.couldNotRead) }
            pos += 1
        }

        func enter() throws { depth += 1; if depth > Calculator.maxDepth { throw Failure(text: Calculator.couldNotRead) } }
        func leave() { depth -= 1 }

        func solve() throws -> Val {
            let v = try total()
            if pos != tokens.count { throw Failure(text: Calculator.couldNotRead) }
            return v
        }

        func total() throws -> Val {
            var v = try term()
            while let c = peekSym(), c == 43 || c == 45 {
                pos += 1
                let w2 = try term()
                v = try add(v, w2, c == 43 ? 1 : -1)
            }
            return v
        }

        func term() throws -> Val {
            var v = try signed()
            while let c = peekSym(), c == 42 || c == 47 {
                pos += 1
                let w2 = try signed()
                guard case .num(let a) = v, case .num(let b) = w2 else { throw Failure(text: Calculator.couldNotRead) }
                if c == 47 && b.isZero { throw Failure(text: Calculator.divideByZero) }
                v = .num(c == 42 ? try qMul(a, b) : try qDiv(a, b))
            }
            return v
        }

        func signed() throws -> Val {
            try enter(); defer { leave() }
            if peekSym() == 45 {
                pos += 1
                let v = try signed()
                guard case .num(let a) = v else { throw Failure(text: Calculator.couldNotRead) }
                return .num(qNeg(a))
            }
            let v = try percent()
            if peekSym() == 94 {
                pos += 1
                let e = try signed()
                guard case .num(let a) = v, case .num(let b) = e else { throw Failure(text: Calculator.couldNotRead) }
                return .num(try power(a, b))
            }
            return v
        }

        func percent() throws -> Val {
            var v = try atom()
            while peekSym() == 37 {
                pos += 1
                guard case .num(let a) = v else { throw Failure(text: Calculator.couldNotRead) }
                v = .num(try qDiv(a, qInt(100)))
            }
            return v
        }

        func atom() throws -> Val {
            try enter(); defer { leave() }
            let t = try take()
            switch t {
            case .sym(40):
                let v = try total()
                try takeSym(")")
                return v
            case .sqrt:
                try takeSym("(")
                let v = try total()
                try takeSym(")")
                guard case .num(let a) = v else { throw Failure(text: Calculator.couldNotRead) }
                if a.isNeg { throw Failure(text: Calculator.noRealAnswer) }
                let x = qDouble(a)
                if !x.isFinite { throw Failure(text: Calculator.tooLarge) }
                return .num(try exactOrFloat(x.squareRoot()))
            case .sym: throw Failure(text: Calculator.couldNotRead)
            case .clock(let m): return .clock(m)
            case .num(let q): return .num(q)
            }
        }

        /// A whole number's remainder after division by a day, `Python's %`.
        func mod(_ n: CalcInt) -> Int {
            let r = n.quotRem(CalcInt(Calculator.day), w).r
            let v = r.asInt ?? 0
            return v < 0 ? v + Calculator.day : v
        }

        func add(_ a: Val, _ b: Val, _ sign: Int) throws -> Val {
            let bad = Failure(text: Calculator.couldNotRead)
            switch (a, b) {
            case (.clock(let x), .clock(let y)):
                if sign > 0 { throw bad }
                return .span(qInt(((x - y) % Calculator.day + Calculator.day) % Calculator.day))
            case (.clock(let x), .num(let q)), (.clock(let x), .span(let q)):
                guard q.isInt else { throw bad }
                let m = mod(sign > 0 ? q.n : q.n.negated)
                return .clock((x + m) % Calculator.day)
            case (.num, .clock), (.span, .clock):
                if sign < 0 { throw bad }
                return try add(b, a, 1)
            default:
                var isSpan = false
                var x = qInt(0), y = qInt(0)
                switch a { case .num(let q): x = q; case .span(let q): x = q; isSpan = true; default: break }
                switch b { case .num(let q): y = q; case .span(let q): y = q; isSpan = true; default: break }
                let r = sign > 0 ? try qAdd(x, y) : try qSub(x, y)
                return isSpan ? .span(r) : .num(r)
            }
        }

        func power(_ a: Q, _ b: Q) throws -> Q {
            if a.isZero && b.isNeg { throw Failure(text: Calculator.divideByZero) }
            let bAbs = Q(n: b.n.magnitude, d: b.d)
            if CalcInt.compare(bAbs.n, CalcInt(1000).times(bAbs.d, w)) > 0 { throw Failure(text: Calculator.tooLarge) }
            if !a.isZero && !b.isZero {
                let da = CalcInt.ratioToDouble(a.n.magnitude, a.d, w)
                let lg = da.isFinite && da > 0 ? abs(log10(da)) : Double.infinity
                if qDouble(bAbs) * lg > 15 { throw Failure(text: Calculator.tooLarge) }
            }
            if b.isInt {
                let e = b.n.asInt ?? 0
                let k = abs(e)
                let n = a.n.power(k, w), d = a.d.power(k, w)
                try check()
                if n.bitWidth > Calculator.maxBits || d.bitWidth > Calculator.maxBits { throw Failure(text: Calculator.tooLarge) }
                return e >= 0 ? Q(n: n, d: d) : (n.neg ? Q(n: d.negated, d: n.negated) : Q(n: d, d: n))
            }
            if a.isNeg { throw Failure(text: Calculator.noRealAnswer) }
            let x = pow(qDouble(a), qDouble(b))
            return try exactOrFloat(x)
        }

        // MARK: writing

        func show(_ v: Val) throws -> String {
            switch v {
            case .clock(let m):
                return "\((m / 60 - 1 + 12) % 12 + 1):" + (m % 60 < 10 ? "0" : "") + "\(m % 60) " + (m < 720 ? "AM" : "PM")
            case .span(let q):
                guard !q.isNeg, q.isInt else { throw Failure(text: Calculator.couldNotRead) }
                let (hq, mr) = q.n.quotRem(CalcInt(60), w)
                try check()
                let h = hq.digits(), m = mr.asInt ?? 0
                var words: [String] = []
                if !hq.isZero { words.append("\(h) hour" + (h == "1" ? "" : "s")) }
                if m > 0 { words.append("\(m) minute" + (m == 1 ? "" : "s")) }
                return words.isEmpty ? "0 minutes" : words.joined(separator: " ")
            case .num(let q):
                return try showNumber(q)
            }
        }

        func showNumber(_ q: Q) throws -> String {
            let mag = q.n.magnitude
            if CalcInt.compare(mag, CalcInt.pow10(15, w).times(q.d, w)) >= 0 { throw Failure(text: Calculator.tooLarge) }
            var places = 2
            if !q.isZero && CalcInt.compare(mag, q.d) < 0 {
                let x = abs(qDouble(Q(n: mag, d: q.d)))
                let fl = x > 0 ? Int(floor(log10(x))) : -325
                places = max(2, 1 - fl)
            }
            // Decimal(n) / Decimal(d): 28 significant digits, ties to even
            let ln = mag.digits().count, lm = q.d.digits().count
            var e = (ln - lm) - 28
            func quotient(_ e: Int) throws -> (CalcInt, CalcInt, CalcInt) {
                var num = mag, den = q.d
                if e < 0 { num = num.times(CalcInt.pow10(-e, w), w) } else { den = den.times(CalcInt.pow10(e, w), w) }
                try check()
                let (qq, r) = num.quotRem(den, w)
                return (qq, r, den)
            }
            var (qq, r, den) = try quotient(e)
            let limit = CalcInt.pow10(28, w)
            if CalcInt.compare(qq, limit) >= 0 { e += 1; (qq, r, den) = try quotient(e) }
            let twice = r.shiftedLeft(1)
            let c = CalcInt.compare(twice, den)
            if c > 0 || (c == 0 && !qq.isEven) { qq = qq + .one }
            // quantize to `places` decimals, ties away from zero: value = qq * 10^e
            let shift = e + places
            var scaled: CalcInt
            if shift >= 0 { scaled = qq.times(CalcInt.pow10(shift, w), w) }
            else {
                let p = CalcInt.pow10(-shift, w)
                let (a, b) = qq.quotRem(p, w)
                scaled = a
                if CalcInt.compare(b.shiftedLeft(1), p) >= 0 { scaled = scaled + .one }
            }
            try check()
            var digits = scaled.digits()
            if digits.count <= places { digits = String(repeating: "0", count: places - digits.count + 1) + digits }
            let intPart = String(digits.dropLast(places)), frac = String(digits.suffix(places))
            var grouped = ""
            for (i, ch) in intPart.reversed().enumerated() {
                if i > 0 && i % 3 == 0 { grouped.append(",") }
                grouped.append(ch)
            }
            var text = String(grouped.reversed()) + "." + frac
            // trailing zeros of the fraction, then the point
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            if q.isNeg { text = "-" + text }
            // exact when the written number is the value: scaled / 10^places == n / d
            let exact = CalcInt.compare(scaled.times(q.d, w), mag.times(CalcInt.pow10(places, w), w)) == 0
            try check()
            return exact ? text : "about " + text
        }
    }
}
