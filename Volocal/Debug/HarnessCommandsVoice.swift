#if DEBUG
import AVFoundation
import Foundation

private let logger = VLog.logger("harness")

/// Companion voice harness (docs/ai/companion-voice-plan.md): `voice_measure_branches` measures the two branches' latency
/// difference that fixes Delay D, and the shared WAV writer of `tts_capture`.
@MainActor
enum HarnessCommandsVoice {
    /// Writes 24 kHz mono float samples to `Documents/harness/outbox/<name>.wav`.
    static func writeWav(_ samples: [Float], sampleRate: Double, name: String) throws {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("harness/outbox")
        let url = dir.appendingPathComponent("\(name).wav")
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(max(samples.count, 1))) else { return }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { if let b = $0.baseAddress { buf.floatChannelData![0].update(from: b, count: samples.count) } }
        try? FileManager.default.removeItem(at: url)
        let f = try AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try f.write(from: buf)
    }

    /// 1 ms RMS envelope (24 kHz: 24 samples per bin).
    nonisolated static func envelope(_ x: ArraySlice<Float>, binSamples: Int = 24) -> [Float] {
        let bins = x.count / binSamples
        var out = [Float](repeating: 0, count: bins)
        let base = x.startIndex
        for b in 0..<bins {
            var acc: Float = 0
            for i in 0..<binSamples { let v = x[base + b * binSamples + i]; acc += v * v }
            out[b] = (acc / Float(binSamples)).squareRoot()
        }
        return out
    }

    /// The shift (in bins) at which `post` best matches `template`: argmax over s of sum template[i] * post[i + s].
    nonisolated static func bestShift(template: [Float], post: [Float], range: ClosedRange<Int>) -> Int {
        var best = Int.min, bestScore: Float = -.infinity
        for s in range {
            var acc: Float = 0
            for i in 0..<template.count where template[i] != 0 {
                let j = i + s
                if j >= 0 && j < post.count { acc += template[i] * post[j] }
            }
            if acc > bestScore { bestScore = acc; best = s }
        }
        return best
    }

    /// Centre (bin) of the longest quiet run in the envelope that has sound on both sides.
    nonisolated static func splitBin(_ env: [Float]) -> Int? {
        guard let peak = env.max(), peak > 0 else { return nil }
        let quiet = peak * 0.05
        var bestStart = -1, bestLen = 0, runStart = -1
        var seenSound = false
        for (i, v) in env.enumerated() {
            if v < quiet { if runStart < 0 { runStart = i } }
            else {
                if runStart >= 0, seenSound, i - runStart > bestLen { bestStart = runStart; bestLen = i - runStart }
                runStart = -1; seenSound = true
            }
        }
        return bestLen > 0 ? bestStart + bestLen / 2 : nil
    }

    /// Three 200 ms white-noise bursts separated by 200 ms gaps (deterministic noise), `lead` seconds of silence in front.
    nonisolated static func burstBuffer(sampleRate: Double, lead: Double) -> [Float] {
        let n = Int(0.2 * sampleRate)
        var out = [Float](repeating: 0, count: Int(lead * sampleRate))
        var seed: UInt32 = 0x1234_5678
        for _ in 0..<3 {
            for i in 0..<n {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let noise = Float(seed >> 8) / Float(1 << 24) * 2 - 1
                let edge = min(1, Float(min(i, n - 1 - i)) / Float(0.001 * sampleRate))
                out.append(0.5 * noise * edge)
            }
            out.append(contentsOf: [Float](repeating: 0, count: n))
        }
        return out
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared

        // voice_measure_branches{}: plan 2.1. One run at speed 1.0, effect on, breathing off, Delay D 0: buffer 1 plays
        // through branch A alone (dual amount forced 0), its `.dataPlayedBack` mutes the stage and forces the dual amount
        // to 1, buffer 2 then plays through branch B alone. Each branch's lag is the peak of the cross-correlation of the
        // 1 ms RMS envelope of its half of the post-chain capture with the same half of the pre-effect capture; the start
        // offset between the two captures is the same for both halves and cancels in the difference.
        h.register("voice_measure_branches") { args in
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let a = pipeline.sharedAudio
            guard a.engineIsRunning else { throw HarnessError("engine not running") }
            let sr = a.ttsFormat.sampleRate
            let saved = (effect: a.companionEffect, breathing: a.breathing, rate: a.playbackRate, delay: a.debugHarmonyDelaySeconds)
            defer {
                a.debugCompanionMeasure(muteStage: false, forceDual: 0)
                a.debugSetHarmonyDelay(saved.delay)
                a.playbackRate = saved.rate; a.breathing = saved.breathing; a.companionEffect = saved.effect
            }
            a.playbackRate = 1.0; a.companionEffect = true; a.breathing = false
            a.debugSetHarmonyDelay(0)
            a.debugCompanionMeasure(muteStage: false, forceDual: 1)
            let first = burstBuffer(sampleRate: sr, lead: 0), second = burstBuffer(sampleRate: sr, lead: 1.0)
            a.startCapture()
            a.scheduleTTSBuffer(first) { a.debugCompanionMeasure(muteStage: true, forceDual: 2) }
            a.scheduleTTSBuffer(second)
            _ = await a.waitForPlaybackCompletion()
            try await Task.sleep(for: .milliseconds(800))
            let cap = a.stopCapture()
            guard cap.pcm.count == first.count + second.count else { throw HarnessError("pre-effect capture holds \(cap.pcm.count) samples, expected \(first.count + second.count)") }
            guard !cap.post.isEmpty else { throw HarnessError("post-chain capture is empty") }
            try writeWav(cap.pcm, sampleRate: sr, name: "voice_measure_pre")
            try writeWav(cap.post, sampleRate: sr, name: "voice_measure_post")

            let bin = 24
            let preA = envelope(cap.pcm[0..<first.count][...]), preB = envelope(cap.pcm[first.count...])
            let postAll = envelope(cap.post[...])
            guard let split = splitBin(postAll) else { throw HarnessError("post-chain capture holds no bursts") }
            let firstBins = first.count / bin
            // Absolute bin positions: the pre half sits where it was played, the post half where it was captured.
            var tA = [Float](repeating: 0, count: firstBins + preB.count), tB = tA
            for i in 0..<preA.count { tA[i] = preA[i] }
            for i in 0..<preB.count { tB[firstBins + i] = preB[i] }
            var pA = postAll, pB = postAll
            for i in 0..<postAll.count { if i >= split { pA[i] = 0 } else { pB[i] = 0 } }
            let range = -2000...4000
            let lagA = bestShift(template: tA, post: pA, range: range)
            let lagB = bestShift(template: tB, post: pB, range: range)
            let d = 15.0 + Double(lagA - lagB)
            logger.info("[voice] branches lagA=\(lagA) lagB=\(lagB) D=\(d) ms postRate=\(Int(cap.postRate))")
            return ["lagAms": lagA, "lagBms": lagB, "dMs": d, "dSeconds": d / 1000, "splitMs": split, "postRate": cap.postRate,
                    "preSamples": cap.pcm.count, "postSamples": cap.post.count,
                    "postPeak": cap.post.reduce(Float(0)) { max($0, abs($1)) }] as [String: Any]
        }
    }
}
#endif
