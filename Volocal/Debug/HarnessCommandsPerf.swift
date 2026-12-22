#if DEBUG
import Foundation
import UIKit
import QuartzCore

private let logger = VLog.logger("harness")

/// X02 harness: `perf_run{seconds?,governor?,state?,sampleS?}` runs the sustained load pass in-process. It loops
/// LLM turns (decode + TTS speech + the face speaking together), changes the mood every ~3 s, samples render rate /
/// p95 frame / allocs per frame / footprint / CPU / thermal / memory warnings every `sampleS` (default 2 s), writes
/// `Documents/harness/outbox/X02-perf.csv` and returns the summary with the acceptance thresholds evaluated.
///   governor:"off" (default) -> governor disabled at nominal: the face must hold >= 55 Hz, p95 <= 20 ms.
///   governor:"on"            -> governor enabled and forced to `state` (default serious): the face must hold the
///                               rate the governor asks for (>= 90 %) with p95 <= 2 frame slots of that rate.
@MainActor
enum HarnessCommandsPerf {
    private static var warnings = 0
    private static var observer: NSObjectProtocol?

    private static let prompts = [
        "Tell me a short story about a robot who learns to paint.",
        "Explain how rainbows form, in a few sentences.",
        "Give me three tips for sleeping better and say why each helps.",
        "Describe a rainy afternoon in a small seaside town.",
        "What is your favourite season, and why? Be cheerful about it.",
        "Tell me something that would make a sleepy person laugh.",
    ]
    private static let moods = ["happy", "sad", "love", "sleepy", "confused", "angry", "excited", "scared", "embarrassed", "amazed", "neutral"]

    private struct Sample {
        var t: Double, hz: Double, p95: Double, allocs: Double, mb: Double, cpu: Double
        var thermal: Int, req: Int, state: String, warn: Int
    }

    private static func pct(_ v: [Double], _ p: Double) -> Double {
        let s = v.sorted(); return s.isEmpty ? 0 : s[min(Int(Double(s.count - 1) * p), s.count - 1)]
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let gov = ThermalGovernor.shared
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HarnessCommandsPerf.warnings += 1 }
            }
        }
        h.register("perf_run") { args in
            guard !FaceHomeState.shared.drawerVisible else { throw HarnessError("perf_run needs the drawer closed") }
            guard pipeline.isReady else { throw HarnessError("pipeline not ready") }
            let seconds = min(max((args["seconds"] as? Double) ?? 180, 6), 600)
            let sampleS = min(max((args["sampleS"] as? Double) ?? 2, 0.5), 10)
            let governorOn = (args["governor"] as? String) == "on"
            let stats = FaceFrameStats.shared
            let savedForced = gov.forcedLevel
            if governorOn {
                gov.setEnabled(true)
                gov.force(ThermalLevel(label: (args["state"] as? String) ?? "serious") ?? .serious)
            } else {
                gov.setEnabled(false)
                gov.force(.nominal)
            }
            defer { gov.setEnabled(true); gov.force(savedForced) }

            VLAllocCountStart()
            defer { VLAllocCountStop(); stats.emptyCanvas = false }
            // Empty-Canvas allocation baseline (as `fps`).
            stats.emptyCanvas = true
            try await Task.sleep(for: .milliseconds(500))
            stats.reset()
            try await Task.sleep(for: .seconds(2))
            let baseFrames = max(stats.count, 1)
            var ba: Int64 = 0, bb: Int64 = 0
            VLAllocCountRead(&ba, &bb)
            let basePerFrame = Double(ba) / Double(baseFrames)
            stats.emptyCanvas = false
            try await Task.sleep(for: .milliseconds(500))

            var samples: [Sample] = []
            stats.reset()
            let warn0 = warnings, llmWarn0 = pipeline.llmManager.local.memoryWarnings
            let turnsStart = pipeline.conversationHistory.count
            var a0: Int64 = 0, b0: Int64 = 0
            VLAllocCountRead(&a0, &b0)
            let t0 = CACurrentMediaTime()
            var winStart = t0, injectedAt = t0, nextMood = t0
            var turn = 0, moodIdx = 0
            var inFlight = false, leftIdle = false
            var maxThermal = 0
            var firstDoneT: Double?
            while CACurrentMediaTime() - t0 < seconds {
                let now = CACurrentMediaTime()
                if now >= nextMood {
                    if let m = Mood.resolveExact(moods[moodIdx % moods.count]) { FaceController.shared.apply(mood: m, intensity: 3, hold: 0) }
                    moodIdx += 1; nextMood = now + 3
                }
                let idle = pipeline.state == .listening || pipeline.state == .idle
                if inFlight {
                    if !idle { leftIdle = true }
                    else if leftIdle || now - injectedAt > 20 {
                        if leftIdle, firstDoneT == nil { firstDoneT = now - t0 }
                        inFlight = false; leftIdle = false
                    }   // finished, or never left idle: re-inject
                }
                if !inFlight && idle {
                    pipeline.debugInjectUtterance(prompts[turn % prompts.count]); turn += 1; inFlight = true; leftIdle = false; injectedAt = now
                }
                try await Task.sleep(for: .milliseconds(100))
                let t = CACurrentMediaTime()
                if t - winStart >= sampleS {
                    var a1: Int64 = 0, b1: Int64 = 0
                    VLAllocCountRead(&a1, &b1)
                    let w = FaceFrameStats.window(stats.timestamps(), from: winStart, to: t)
                    let mb = Double(MemoryBudget.footprint()) / 1_048_576
                    let th = ProcessInfo.processInfo.thermalState.rawValue
                    maxThermal = max(maxThermal, th)
                    let act: FaceActivity = gov.faceSleepy ? .sleepy : (gov.faceIdle ? .idle : .active)
                    samples.append(Sample(t: t - t0, hz: w.renderHz, p95: w.p95FrameMs, allocs: Double(a1 - a0) / Double(max(w.frames, 1)),
                                          mb: mb, cpu: SystemMetrics.appCPUPercent(), thermal: th, req: gov.policy.faceFPS(for: act),
                                          state: String(describing: pipeline.state), warn: warnings - warn0))
                    a0 = a1; winStart = t
                }
            }
            let turnsDone = pipeline.conversationHistory.count - turnsStart
            let whole = FaceFrameStats.window(stats.timestamps(), from: t0, to: CACurrentMediaTime())
            pipeline.resetChat()
            FaceController.shared.apply(mood: .neutral, intensity: 2, hold: 0)

            var csv = "t,renderHz,p95FrameMs,allocsPerFrame,footprintMB,cpuPercent,thermal,requestedFPS,pipelineState,memoryWarnings\n"
            for s in samples {
                csv += String(format: "%.1f,%.1f,%.2f,%.1f,%.1f,%.1f,%d,%d,%@,%d\n", s.t, s.hz, s.p95, s.allocs, s.mb, s.cpu, s.thermal, s.req, s.state, s.warn)
            }
            try csv.write(to: h.outbox.appendingPathComponent("X02-perf.csv"), atomically: true, encoding: .utf8)

            let hz = samples.map(\.hz), p95s = samples.map(\.p95)
            let mbs = samples.map(\.mb)
            // Plateau (plan X02: footprint plateau, no growth > 50 MB): the one-time model warm-up of the first turn is not
            // growth, so compare the steady state after the first completed turn: the first quarter of those samples
            // against the last quarter, for both the peaks and the floors (transient decode/TTS spikes sit between).
            // Quarters when there are enough samples; halves for a short pass; if fewer than 2 samples follow the first
            // completed turn (a very short pass), the whole run is split in halves instead and `plateauBasis` says so.
            var steady = samples.filter { $0.t >= (firstDoneT ?? .infinity) }.map(\.mb)
            var plateauBasis = "afterFirstTurn"
            if steady.count < 2 { steady = mbs; plateauBasis = "wholeRun" }
            let q = steady.count >= 8 ? steady.count / 4 : steady.count / 2
            let early = Array(steady.prefix(q)), late = Array(steady.suffix(q))
            let growthMB = q >= 1 ? max((late.max() ?? 0) - (early.max() ?? 0), (late.min() ?? 0) - (early.min() ?? 0)) : Double.infinity
            let startToMaxMB = (mbs.max() ?? 0) - (mbs.first ?? 0)
            let maxAllocs = samples.map(\.allocs).max() ?? 0
            let warnTotal = (warnings - warn0) + (pipeline.llmManager.local.memoryWarnings - llmWarn0)
            var thresholds: [String: Bool] = ["footprintPlateau": growthMB <= 50, "thermalNotCritical": maxThermal < 3,
                                              "noMemoryWarnings": warnTotal == 0, "turns": turnsDone >= 2, "samples": samples.count >= 3]
            if governorOn {
                let ratios = samples.map { $0.hz / Double(max($0.req, 1)) }
                let slotMs = 1000.0 / Double(max(samples.map(\.req).min() ?? 20, 1))
                thresholds["governorRate>=90%"] = pct(ratios, 0.05) >= 0.9
                thresholds["p95<=2slots"] = pct(p95s, 0.95) <= 2 * slotMs
            } else {
                thresholds["renderHz>=55"] = pct(hz, 0.05) >= 55 && whole.renderHz >= 55
                thresholds["p95<=20ms"] = pct(p95s, 0.95) <= 20
                thresholds["allocsWithinBudget"] = maxAllocs <= basePerFrame + 50
            }
            let pass = thresholds.values.allSatisfy { $0 }
            logger.info("[perf] pass=\(pass) governor=\(governorOn ? "on" : "off") hz_p5=\(pct(hz, 0.05)) p95_ms=\(pct(p95s, 0.95)) growthMB=\(growthMB) maxThermal=\(maxThermal) warnings=\(warnTotal) turns=\(turnsDone)")
            return ["config": Harness.buildConfig, "governor": governorOn ? "on" : "off", "seconds": seconds, "samples": samples.count,
                    "renderHz": whole.renderHz, "renderHzP5": pct(hz, 0.05), "p95FrameMs": pct(p95s, 0.95), "maxFrameMs": whole.maxFrameMs,
                    "allocsPerFrameMax": maxAllocs, "baselineAllocsPerFrame": basePerFrame,
                    "footprintStartMB": mbs.first ?? 0, "footprintStartToMaxMB": startToMaxMB, "firstTurnDoneS": firstDoneT ?? -1, "footprintMaxMB": mbs.max() ?? 0, "footprintGrowthMB": growthMB, "plateauBasis": plateauBasis,
                    "maxThermal": maxThermal, "memoryWarnings": warnTotal, "turns": turnsDone,
                    "thresholds": thresholds, "pass": pass, "csv": "harness/outbox/X02-perf.csv"] as [String: Any]
        }
    }
}
#endif
