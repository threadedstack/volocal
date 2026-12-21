#if DEBUG
import Foundation
import QuartzCore

private let logger = VLog.logger("harness")

/// X04 harness commands: `set_thermal`, `get_thermal`, plus the `thermal` and `stt` state sections.
@MainActor
enum HarnessCommandsThermal {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let gov = ThermalGovernor.shared

        // set_thermal {state: nominal|fair|serious|critical|clear, enabled?: Bool, vadGate?: Bool|null, idle?: Bool}
        // `state` forces a level (the real notification keeps tracking underneath); `clear` returns to the system state.
        h.register("set_thermal") { args in
            if let s = args["state"] as? String {
                if s == "clear" || s == "system" { gov.force(nil) }
                else if let l = ThermalLevel(label: s) { gov.force(l) }
                else { throw HarnessError("unknown thermal state '\(s)' (nominal|fair|serious|critical|clear)") }
            }
            if let e = args["enabled"] as? Bool { gov.setEnabled(e) }
            if args.keys.contains("vadGate") { gov.forceVADGate(args["vadGate"] as? Bool) }
            if let idle = args["idle"] as? Bool { gov.faceIdle = idle }
            if let b = args["userBrightness"] as? Double { gov.setUserBrightness(b) }
            if let sl = args["sleepy"] as? Bool { gov.faceSleepy = sl }
            return gov.json
        }
        h.register("get_thermal") { _ in gov.json }
        // thermal_fps {seconds?: 3}: the measured Canvas render rate of the real RobotFaceView (Canvas closure invocations,
        // not display-link ticks) over a window, next to what the governor asks for and the glow it applies.
        h.register("thermal_fps") { args in
            guard !FaceHomeState.shared.drawerVisible else { throw HarnessError("thermal_fps needs the drawer closed") }
            let secs = min(max((args["seconds"] as? Double) ?? 3, 0.5), 20)
            let stats = FaceFrameStats.shared
            try await Task.sleep(nanoseconds: 700_000_000)   // let the new TimelineView interval take effect
            stats.reset()
            let t0 = CACurrentMediaTime()
            try await Task.sleep(nanoseconds: UInt64(secs * 1e9))
            let w = FaceFrameStats.window(stats.timestamps(), from: t0, to: CACurrentMediaTime())
            let act: FaceActivity = gov.faceSleepy ? .sleepy : (gov.faceIdle ? .idle : .active)
            let r: [String: Any] = ["renderHz": (w.renderHz * 10).rounded() / 10, "frames": w.frames, "seconds": secs,
                                    "requestedFPS": gov.policy.faceFPS(for: act), "glow": gov.policy.glow.rawValue,
                                    "config": Harness.buildConfig, "state": gov.level.label, "activity": act.rawValue,
                                    "faceOnScreen": FaceHomeState.shared.faceOnScreen, "chipMounted": ThermalChip.mounted]
            logger.info("[fps] renderHz=\(w.renderHz) requested=\(r["requestedFPS"] ?? 0) glow=\(gov.policy.glow.rawValue) state=\(gov.level.label)")
            return r
        }
        h.register("reset_vad_stats") { _ in pipeline.sttManager.vad.resetStats(); return ["ok": true] }

        h.registerState("thermal") { var d = gov.json; d["chipMounted"] = ThermalChip.mounted; return d }
        h.registerState("stt") {
            let s = pipeline.sttManager.vad.stats
            return ["vadGateEnabled": pipeline.sttManager.vad.enabled, "vadGateWanted": pipeline.sttManager.vad.wanted, "aecActive": pipeline.sttManager.vad.aecActive, "gatedChunks": s.gatedChunks,
                    "gatedProcessed": s.gatedProcessed, "gateOpens": s.opens, "ungatedChunks": s.ungatedChunks,
                    "dutyCycle": s.dutyCycle, "listening": pipeline.sttManager.isListening] as [String: Any]
        }
    }
}
#endif
