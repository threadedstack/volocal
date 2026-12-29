import Foundation

/// Counts the limb steps a calculation takes, so no input can keep the calculator busy for long. Running out is `number too large`.
final class CalcMeter {
    var left: Int
    init(_ n: Int) { left = n }
    var spent: Bool { left < 0 }
    @inline(__always) func charge(_ n: Int) { left -= n }
}

/// Whole numbers of any size (the reference calculator computes with Python's unbounded ints and `Fraction`).
/// Sign and magnitude; the magnitude is little-endian 32-bit limbs with no zero limb at the top, zero is `[]` and not negative.
struct CalcInt: Equatable {
    var neg: Bool
    var mag: [UInt32]

    static let zero = CalcInt(neg: false, mag: [])
    static let one = CalcInt(1)

    init(neg: Bool, mag: [UInt32]) {
        var m = mag
        while let l = m.last, l == 0 { m.removeLast() }
        self.mag = m
        self.neg = m.isEmpty ? false : neg
    }

    init(_ v: Int) {
        var u = v.magnitude
        var m: [UInt32] = []
        while u > 0 { m.append(UInt32(truncatingIfNeeded: u)); u >>= 32 }
        self.init(neg: v < 0, mag: m)
    }

    var isZero: Bool { mag.isEmpty }
    var isOne: Bool { !neg && mag == [1] }
    var bitWidth: Int { mag.isEmpty ? 0 : mag.count * 32 - mag.last!.leadingZeroBitCount }
    var negated: CalcInt { CalcInt(neg: !neg, mag: mag) }
    var magnitude: CalcInt { CalcInt(neg: false, mag: mag) }
    var isEven: Bool { mag.isEmpty || mag[0] & 1 == 0 }

    /// The value as an `Int` when it fits.
    var asInt: Int? {
        if mag.count > 2 { return nil }
        var u: UInt64 = 0
        for (i, l) in mag.enumerated() { u |= UInt64(l) << (32 * UInt64(i)) }
        if neg { return u <= UInt64(Int.max) + 1 ? Int(truncatingIfNeeded: 0 &- u) : nil }
        return u <= UInt64(Int.max) ? Int(u) : nil
    }

    // MARK: magnitudes

    static func cmpMag(_ a: [UInt32], _ b: [UInt32]) -> Int {
        if a.count != b.count { return a.count < b.count ? -1 : 1 }
        var i = a.count - 1
        while i >= 0 {
            if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
            i -= 1
        }
        return 0
    }

    static func addMag(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        let (x, y) = a.count >= b.count ? (a, b) : (b, a)
        var r = [UInt32](); r.reserveCapacity(x.count + 1)
        var carry: UInt64 = 0
        for i in 0..<x.count {
            let s = UInt64(x[i]) + (i < y.count ? UInt64(y[i]) : 0) + carry
            r.append(UInt32(truncatingIfNeeded: s)); carry = s >> 32
        }
        if carry > 0 { r.append(UInt32(carry)) }
        return r
    }

    /// a - b, a >= b.
    static func subMag(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var r = [UInt32](); r.reserveCapacity(a.count)
        var borrow: Int64 = 0
        for i in 0..<a.count {
            var d = Int64(a[i]) - (i < b.count ? Int64(b[i]) : 0) - borrow
            if d < 0 { d += 1 << 32; borrow = 1 } else { borrow = 0 }
            r.append(UInt32(d))
        }
        return r
    }

    static func mulMag(_ a: [UInt32], _ b: [UInt32], _ w: CalcMeter) -> [UInt32] {
        if a.isEmpty || b.isEmpty { return [] }
        w.charge(a.count * b.count)
        if w.spent { return [] }
        var r = [UInt32](repeating: 0, count: a.count + b.count)
        for i in 0..<a.count {
            var carry: UInt64 = 0
            let ai = UInt64(a[i])
            if ai == 0 { continue }
            for j in 0..<b.count {
                let t = ai * UInt64(b[j]) + UInt64(r[i + j]) + carry
                r[i + j] = UInt32(truncatingIfNeeded: t); carry = t >> 32
            }
            r[i + b.count] = UInt32(carry)
        }
        return r
    }

    static func shlMag(_ a: [UInt32], _ bits: Int) -> [UInt32] {
        if a.isEmpty { return [] }
        let limbs = bits / 32, s = bits % 32
        var r = [UInt32](repeating: 0, count: limbs)
        if s == 0 { r.append(contentsOf: a); return r }
        var carry: UInt32 = 0
        for l in a { r.append((l << UInt32(s)) | carry); carry = l >> UInt32(32 - s) }
        if carry > 0 { r.append(carry) }
        return r
    }

    static func shrMag(_ a: [UInt32], _ bits: Int) -> [UInt32] {
        let limbs = bits / 32, s = bits % 32
        if limbs >= a.count { return [] }
        var r = Array(a[limbs...])
        if s > 0 {
            for i in 0..<r.count {
                let hi: UInt32 = i + 1 < r.count ? r[i + 1] << UInt32(32 - s) : 0
                r[i] = (r[i] >> UInt32(s)) | hi
            }
        }
        return r
    }

    /// Quotient and remainder of magnitudes (Knuth, algorithm D). `v` is not zero.
    static func divModMag(_ u: [UInt32], _ v: [UInt32], _ w: CalcMeter) -> (q: [UInt32], r: [UInt32]) {
        if cmpMag(u, v) < 0 { return ([], u) }
        w.charge((u.count - v.count + 1) * v.count + u.count)
        if w.spent { return ([], []) }
        if v.count == 1 {
            var q = [UInt32](repeating: 0, count: u.count)
            var rem: UInt64 = 0
            let d = UInt64(v[0])
            var i = u.count - 1
            while i >= 0 {
                let cur = (rem << 32) | UInt64(u[i])
                q[i] = UInt32(cur / d); rem = cur % d
                i -= 1
            }
            return (q, rem == 0 ? [] : [UInt32(rem)])
        }
        let n = v.count, m = u.count - v.count
        let s = v[n - 1].leadingZeroBitCount
        var vn = shlMag(v, s)
        var un = shlMag(u, s)
        while vn.count < n { vn.append(0) }
        while un.count < u.count + 1 { un.append(0) }
        var q = [UInt32](repeating: 0, count: m + 1)
        let b: UInt64 = 1 << 32
        var j = m
        while j >= 0 {
            let num = (UInt64(un[j + n]) << 32) | UInt64(un[j + n - 1])
            var qhat = num / UInt64(vn[n - 1])
            var rhat = num % UInt64(vn[n - 1])
            while qhat >= b || qhat * UInt64(vn[n - 2]) > ((rhat << 32) | UInt64(un[j + n - 2])) {
                qhat -= 1; rhat += UInt64(vn[n - 1])
                if rhat >= b { break }
            }
            var borrow: Int64 = 0
            var carry: UInt64 = 0
            for i in 0..<n {
                let p = qhat * UInt64(vn[i]) + carry
                carry = p >> 32
                let t = Int64(un[i + j]) - borrow - Int64(p & 0xFFFF_FFFF)
                un[i + j] = UInt32(truncatingIfNeeded: t)
                borrow = t < 0 ? 1 : 0
            }
            let t = Int64(un[j + n]) - borrow - Int64(carry)
            un[j + n] = UInt32(truncatingIfNeeded: t)
            if t < 0 {
                qhat -= 1
                var c: UInt64 = 0
                for i in 0..<n {
                    let s2 = UInt64(un[i + j]) + UInt64(vn[i]) + c
                    un[i + j] = UInt32(truncatingIfNeeded: s2); c = s2 >> 32
                }
                un[j + n] = UInt32(truncatingIfNeeded: UInt64(un[j + n]) + c)
            }
            q[j] = UInt32(truncatingIfNeeded: qhat)
            j -= 1
        }
        var r = Array(un[0..<n])
        while let l = r.last, l == 0 { r.removeLast() }
        return (q, shrMag(r, s))
    }

    // MARK: signed operations

    static func + (a: CalcInt, b: CalcInt) -> CalcInt {
        if a.neg == b.neg { return CalcInt(neg: a.neg, mag: addMag(a.mag, b.mag)) }
        let c = cmpMag(a.mag, b.mag)
        if c == 0 { return .zero }
        return c > 0 ? CalcInt(neg: a.neg, mag: subMag(a.mag, b.mag)) : CalcInt(neg: b.neg, mag: subMag(b.mag, a.mag))
    }
    static func - (a: CalcInt, b: CalcInt) -> CalcInt { a + b.negated }
    static func < (a: CalcInt, b: CalcInt) -> Bool { compare(a, b) < 0 }
    static func compare(_ a: CalcInt, _ b: CalcInt) -> Int {
        if a.neg != b.neg { return a.neg ? -1 : 1 }
        let c = cmpMag(a.mag, b.mag)
        return a.neg ? -c : c
    }

    func times(_ o: CalcInt, _ w: CalcMeter) -> CalcInt { CalcInt(neg: neg != o.neg, mag: Self.mulMag(mag, o.mag, w)) }

    /// Truncating division of magnitudes' quotient with the sign of the product; remainder takes the dividend's sign.
    func quotRem(_ o: CalcInt, _ w: CalcMeter) -> (q: CalcInt, r: CalcInt) {
        let (q, r) = Self.divModMag(mag, o.mag, w)
        return (CalcInt(neg: neg != o.neg, mag: q), CalcInt(neg: neg, mag: r))
    }

    var trailingZeroBits: Int {
        var n = 0
        for l in mag { if l == 0 { n += 32 } else { return n + l.trailingZeroBitCount } }
        return n
    }
    var isPowerOfTwo: Bool { !mag.isEmpty && mag.last!.nonzeroBitCount == 1 && mag.dropLast().allSatisfy { $0 == 0 } }

    static func gcd(_ a: CalcInt, _ b: CalcInt, _ w: CalcMeter) -> CalcInt {
        // a denominator that is a power of two (every fraction made from a `Double`) needs no division
        for (x, p) in [(a, b), (b, a)] where p.isPowerOfTwo {
            return CalcInt.one.shiftedLeft(min(x.isZero ? Int.max : x.trailingZeroBits, p.bitWidth - 1))
        }
        var x = a.mag, y = b.mag
        while !y.isEmpty {
            if w.spent { return .one }
            let r = divModMag(x, y, w).r
            x = y; y = r
        }
        return CalcInt(neg: false, mag: x)
    }

    func power(_ e: Int, _ w: CalcMeter) -> CalcInt {
        var result = CalcInt.one, base = self, k = e
        while k > 0 {
            if k & 1 == 1 { result = result.times(base, w) }
            k >>= 1
            if k > 0 { base = base.times(base, w) }
            if w.spent { return .zero }
        }
        return result
    }

    func shiftedLeft(_ bits: Int) -> CalcInt { CalcInt(neg: neg, mag: Self.shlMag(mag, bits)) }
    func shiftedRight(_ bits: Int) -> CalcInt { CalcInt(neg: neg, mag: Self.shrMag(mag, bits)) }

    // MARK: decimal text

    /// Digits (values 0...9) of an unsigned decimal number.
    static func fromDigits(_ d: [UInt8], _ w: CalcMeter) -> CalcInt {
        var mag: [UInt32] = []
        var i = 0
        while i < d.count {
            let take = min(9, d.count - i)
            var chunk: UInt64 = 0, scale: UInt64 = 1
            for k in 0..<take { chunk = chunk * 10 + UInt64(d[i + k]); scale *= 10 }
            var carry = chunk
            w.charge(mag.count + 1)
            for k in 0..<mag.count {
                let t = UInt64(mag[k]) * scale + carry
                mag[k] = UInt32(truncatingIfNeeded: t); carry = t >> 32
            }
            if carry > 0 { mag.append(UInt32(carry)) }
            i += take
        }
        return CalcInt(neg: false, mag: mag)
    }

    static func pow10(_ n: Int, _ w: CalcMeter) -> CalcInt { CalcInt(10).power(n, w) }

    /// Decimal digits of the magnitude.
    func digits() -> String {
        if mag.isEmpty { return "0" }
        var parts: [UInt32] = []
        var cur = mag
        while !cur.isEmpty {
            var rem: UInt64 = 0
            var i = cur.count - 1
            while i >= 0 {
                let t = (rem << 32) | UInt64(cur[i])
                cur[i] = UInt32(t / 1_000_000_000); rem = t % 1_000_000_000
                i -= 1
            }
            while let l = cur.last, l == 0 { cur.removeLast() }
            parts.append(UInt32(rem))
        }
        var s = String(parts.last!)
        for p in parts.dropLast().reversed() {
            let t = String(p)
            s += String(repeating: "0", count: 9 - t.count) + t
        }
        return s
    }

    // MARK: floating point

    /// The exact value of a finite whole-number `Double`'s magnitude and sign (`Fraction(round(x))`).
    static func fromWholeDouble(_ x: Double) -> CalcInt {
        let a = x.magnitude
        if a < 1 { return .zero }
        let e = Int(a.exponent) - 52
        let m = UInt64(a.significandBitPattern | (1 << 52))
        let base = CalcInt(neg: false, mag: [UInt32(truncatingIfNeeded: m), UInt32(m >> 32)])
        let v = e >= 0 ? base.shiftedLeft(e) : base.shiftedRight(-e)
        return x < 0 ? v.negated : v
    }

    /// `n / d` rounded to the nearest `Double` (ties to even), as Python's `int / int`. Infinite when too large. `d` is positive.
    static func ratioToDouble(_ n: CalcInt, _ d: CalcInt, _ w: CalcMeter) -> Double {
        if n.isZero { return 0 }
        let shift = 55 - (n.bitWidth - d.bitWidth)
        var num = n.magnitude, den = d
        if shift >= 0 { num = num.shiftedLeft(shift) } else { den = den.shiftedLeft(-shift) }
        let (q, r) = num.quotRem(den, w)
        // q has 55 or 56 bits; fold the remainder into a sticky bit
        var qm = q.mag
        var sticky = !r.isZero
        var qv: UInt64 = 0
        for (i, l) in qm.enumerated() where i < 2 { qv |= UInt64(l) << (32 * UInt64(i)) }
        qm = []
        var exp = -shift
        let width = 64 - qv.leadingZeroBitCount
        var extra = width - 53
        if extra < 1 { extra = 0 }
        if extra > 0 {
            let low = qv & ((1 << UInt64(extra)) - 1)
            let half: UInt64 = 1 << UInt64(extra - 1)
            qv >>= UInt64(extra); exp += extra
            if low > half || (low == half && (sticky || qv & 1 == 1)) { qv += 1 }
            sticky = false
        }
        let out = scalbn(Double(qv), exp)
        return n.neg ? -out : out
    }
}
