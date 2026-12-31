// The approved prototype of the companion voice (recipes 20-hybrid-dry and 33-breathing-deep), rendered offline: validation/vs01.sh
// renders the dry capture of each run with it and validation/vs01-analysis.py compares the phone's chain with the render.
// Usage: vs01-fx <in.wav> <outDir> <recipe>
// Pre-stages (comb, vocoder) are plain per-sample loops: the same math a render block runs on the phone. Post-stages are the real
// AVAudioUnit nodes (time-pitch, EQ) rendered through AVAudioEngine's offline manual-rendering mode.
import AVFoundation
import Foundation

struct Recipe {
    let name: String
    let pre: ([Float], Double) -> [Float]
    let graph: (AVAudioEngine, AVAudioNode, AVAudioFormat) -> AVAudioNode   // returns the last node
}

// MARK: - Pre-stage DSP (render-block style)

/// Biquad band-pass (constant skirt gain), direct form 1.
struct Biquad {
    var b0: Float, b1: Float, b2: Float, a1: Float, a2: Float
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
    static func bandPass(_ f: Double, q: Double, sr: Double) -> Biquad {
        let w = 2 * Double.pi * f / sr, a = sin(w) / (2 * q), c = cos(w), a0 = 1 + a
        return Biquad(b0: Float(a / a0), b1: 0, b2: Float(-a / a0), a1: Float(-2 * c / a0), a2: Float((1 - a) / a0))
    }
    static func lowPass(_ f: Double, q: Double, sr: Double) -> Biquad {
        let w = 2 * Double.pi * f / sr, a = sin(w) / (2 * q), c = cos(w), a0 = 1 + a
        return Biquad(b0: Float((1 - c) / 2 / a0), b1: Float((1 - c) / a0), b2: Float((1 - c) / 2 / a0), a1: Float(-2 * c / a0), a2: Float((1 - a) / a0))
    }
    mutating func run(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

/// Sibilance pass-through: adds the dry voice above `hz` back (so a vocoder keeps its consonants).
func addHighs(_ dry: [Float], to y: [Float], sr: Double, hz: Double, gain: Float) -> [Float] {
    var lp = Biquad.lowPass(hz, q: 0.707, sr: sr); var out = y
    for i in 0..<dry.count { let l = lp.run(dry[i]); out[i] += (dry[i] - l) * gain }
    return out
}

// MARK: - Component signals (wet parts only, so their amount can change over time)

/// The delayed/resonant part of a comb (what `comb` mixes in).
func combWet(_ x: [Float], sr: Double, ms: Double, feedback: Float) -> [Float] {
    let d = max(1, Int(ms / 1000 * sr)); var buf = [Float](repeating: 0, count: d); var w = 0; var out = x
    for i in 0..<x.count { let delayed = buf[w]; buf[w] = x[i] + delayed * feedback; w = (w + 1) % d; out[i] = delayed }
    return out
}

/// The vocoded signal alone, level-matched to the dry voice (what `vocoder` mixes in).
func vocoderWet(_ x: [Float], sr: Double, bands: Int, carrierHz: Double, lo: Double = 150, hi: Double = 7500) -> [Float] {
    var car = [Float](repeating: 0, count: x.count); var ph = 0.0
    for i in 0..<x.count { car[i] = Float(2 * (ph - floor(ph + 0.5))); ph += carrierHz / sr }
    let ratio = pow(hi / lo, 1.0 / Double(bands - 1))
    let attack = Float(exp(-1 / (0.005 * sr))), release = Float(exp(-1 / (0.030 * sr)))
    var mix = [Float](repeating: 0, count: x.count)
    for b in 0..<bands {
        let f = lo * pow(ratio, Double(b)); let q = 6.0
        var fv = Biquad.bandPass(f, q: q, sr: sr), fc = Biquad.bandPass(f, q: q, sr: sr); var env: Float = 0
        for i in 0..<x.count {
            let v = abs(fv.run(x[i]))
            env = v > env ? attack * env + (1 - attack) * v : release * env + (1 - release) * v
            mix[i] += fc.run(car[i]) * env
        }
    }
    let rmsIn = sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count)), rmsMix = sqrt(mix.reduce(0) { $0 + $1 * $1 } / Float(x.count))
    let g = rmsMix > 0 ? rmsIn / rmsMix : 1
    return mix.map { $0 * g }
}

/// A 0...1 sine whose own speed drifts: rate = base * (1 + depth * sin(2 pi driftHz t)). `phase` offsets it so several
/// modulators meet and part. Returned per sample. `t` is speech time (plan 2.3), as on the phone: a sample at or above 1e-4 in
/// magnitude, or within 100 ms after one, advances it; the wave holds through the rest, so a pause does not jump the effect.
func lfo(_ x: [Float], sr: Double, baseHz: Double, driftHz: Double, driftDepth: Double, phase: Double, floor lo: Float, ceil hi: Float) -> [Float] {
    var out = [Float](repeating: 0, count: x.count); var ph = phase
    var counted = 0, hang = 0
    for i in 0..<x.count {
        var advances = false
        if abs(x[i]) >= 1e-4 { hang = Int(0.1 * sr); advances = true } else if hang > 0 { hang -= 1; advances = true }
        if advances {
            let t = Double(counted) / sr
            ph += 2 * Double.pi * baseHz * (1 + driftDepth * sin(2 * Double.pi * driftHz * t)) / sr
            counted += 1
        }
        out[i] = lo + (hi - lo) * Float(0.5 + 0.5 * sin(ph))
    }
    return out
}

struct Hybrid {
    var combMs = 5.0, combFb: Float = 0.15, combAmt: Float = 0.15
    var vocAmt: Float = 0.12, vocHz = 110.0
    var pitchCents: Float = 150
    /// Modulation: nil = fixed amounts. Otherwise each amount swings between `lo*amt` and `hi*amt` on its own drifting sine.
    var mod: (combHz: Double, vocHz: Double, driftHz: Double, driftDepth: Double, lo: Float, hi: Float)? = nil
}

/// Builds the pre-stage (comb + vocoder parts with their amounts) and the graph for a hybrid.
func hybridPre(_ h: Hybrid) -> ([Float], Double) -> [Float] {
    return { x, sr in
        let cw = combWet(x, sr: sr, ms: h.combMs, feedback: h.combFb)
        let vw = vocoderWet(x, sr: sr, bands: 16, carrierHz: h.vocHz)
        var out = x
        if let m = h.mod {
            let ca = lfo(x, sr: sr, baseHz: m.combHz, driftHz: m.driftHz, driftDepth: m.driftDepth, phase: 0, floor: m.lo * h.combAmt, ceil: m.hi * h.combAmt)
            let va = lfo(x, sr: sr, baseHz: m.vocHz, driftHz: m.driftHz * 0.7, driftDepth: m.driftDepth, phase: 2.1, floor: m.lo * h.vocAmt, ceil: m.hi * h.vocAmt)
            for i in 0..<x.count { out[i] = x[i] * (1 - ca[i] - va[i]) + cw[i] * ca[i] + vw[i] * va[i] }
        } else {
            for i in 0..<x.count { out[i] = x[i] * (1 - h.combAmt - h.vocAmt) + cw[i] * h.combAmt + vw[i] * h.vocAmt }
        }
        // Consonants stay dry on top of the vocoded part.
        return addHighs(x, to: out, sr: sr, hz: 4000, gain: h.vocAmt)
    }
}

func hybridGraph(_ h: Hybrid) -> (AVAudioEngine, AVAudioNode, AVAudioFormat) -> AVAudioNode {
    return { e, src, f in
        var nodes: [AVAudioNode] = [pitch(e, cents: h.pitchCents)]
        nodes.append(eq(e, bands: [(.highPass, 110, 0.7, 0), (.parametric, 4000, 1.0, 2.5), (.highShelf, 9000, 0.7, 1.5)]))
        return chain(e, from: src, nodes, fmt: f)
    }
}

var hybrids: [(String, Hybrid)] = [
    ("20-hybrid-dry", Hybrid()),
    ("33-breathing-deep", { var h = Hybrid(); h.combAmt = 0.3; h.vocAmt = 0.3
        h.mod = (combHz: 0.25, vocHz: 0.18, driftHz: 0.05, driftDepth: 0.7, lo: 0.0, hi: 1.0); return h }()),
]

// MARK: - Graph helpers

func eq(_ e: AVAudioEngine, bands: [(AVAudioUnitEQFilterType, Double, Float, Float)]) -> AVAudioUnitEQ {
    let u = AVAudioUnitEQ(numberOfBands: bands.count)
    for (i, b) in bands.enumerated() {
        u.bands[i].filterType = b.0; u.bands[i].frequency = Float(b.1); u.bands[i].bandwidth = b.2; u.bands[i].gain = b.3; u.bands[i].bypass = false
    }
    e.attach(u); return u
}
func pitch(_ e: AVAudioEngine, cents: Float, overlap: Float = 8) -> AVAudioUnitTimePitch {
    let u = AVAudioUnitTimePitch(); u.pitch = cents; u.overlap = overlap; e.attach(u); return u
}
func chain(_ e: AVAudioEngine, from src: AVAudioNode, _ nodes: [AVAudioNode], fmt: AVAudioFormat) -> AVAudioNode {
    var prev = src
    for n in nodes { e.connect(prev, to: n, format: fmt); prev = n }
    return prev
}

// MARK: - IO

func readMono(_ url: URL) throws -> ([Float], Double) {
    let f = try AVAudioFile(forReading: url)
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: f.fileFormat.sampleRate, channels: 1, interleaved: false)!
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(f.length))!
    try f.read(into: buf)
    return (Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength))), fmt.sampleRate)
}

func writeMono(_ x: [Float], sr: Double, to url: URL) throws {
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false)!
    let f = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sr, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false])
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(x.count))!
    buf.frameLength = AVAudioFrameCount(x.count)
    x.withUnsafeBufferPointer { buf.floatChannelData![0].update(from: $0.baseAddress!, count: x.count) }
    try f.write(from: buf)
}

/// Renders `x` through the recipe's node graph offline (tail: +1 s). The graph runs in stereo;
/// the two channels carry the same signal and channel 0 is kept.
func render(_ x: [Float], sr: Double, build: (AVAudioEngine, AVAudioNode, AVAudioFormat) -> AVAudioNode) throws -> [Float] {
    let e = AVAudioEngine()
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 2, interleaved: false)!
    try e.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 4096)
    let player = AVAudioPlayerNode(); e.attach(player)
    let last = build(e, player, fmt)
    e.connect(last, to: e.mainMixerNode, format: fmt)
    try e.start()
    let inBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(x.count))!
    inBuf.frameLength = AVAudioFrameCount(x.count)
    x.withUnsafeBufferPointer {
        inBuf.floatChannelData![0].update(from: $0.baseAddress!, count: x.count)
        inBuf.floatChannelData![1].update(from: $0.baseAddress!, count: x.count)
    }
    player.scheduleBuffer(inBuf, completionHandler: nil)
    player.play()
    let total = x.count + Int(sr)
    var out = [Float](); out.reserveCapacity(total)
    let outBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
    while out.count < total {
        let n = AVAudioFrameCount(min(4096, total - out.count))
        let st = try e.renderOffline(n, to: outBuf)
        guard st == .success else { break }
        out.append(contentsOf: UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
    }
    e.stop()
    var end = out.count
    while end > 0, abs(out[end - 1]) < 0.001 { end -= 1 }
    return Array(out[..<min(out.count, end + Int(sr * 0.1))])
}

func normalize(_ x: [Float], peak: Float = 0.89) -> [Float] {
    let m = x.map(abs).max() ?? 1; return m > 0 ? x.map { $0 * peak / m } : x
}

let args = CommandLine.arguments
guard args.count >= 4 else { print("usage: vs01-fx <in.wav> <outDir> <recipe>"); exit(1) }
let (dry, sr) = try readMono(URL(fileURLWithPath: args[1]))
let outDir = URL(fileURLWithPath: args[2]); try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let stem = URL(fileURLWithPath: args[1]).deletingPathExtension().lastPathComponent
for (name, h) in hybrids where args[3] == name {
    let t0 = Date()
    let y = try render(hybridPre(h)(dry, sr), sr: sr, build: hybridGraph(h))
    try writeMono(normalize(y), sr: sr, to: outDir.appendingPathComponent("\(stem)__\(name).wav"))
    print("\(name): \(String(format: "%.2f", Date().timeIntervalSince(t0))) s for \(String(format: "%.1f", Double(dry.count) / sr)) s of audio")
}
