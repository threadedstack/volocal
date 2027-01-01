#if DEBUG
import Foundation

/// CKPT harness (validation/ckpt.sh): the real memory-warning handler run once at the state the app is in, a real allocation held to put
/// the footprint a known amount over the plan, and one spoken turn.
@MainActor
enum HarnessCommandsCkpt {
    /// The held allocation (pages filled with random bytes, so they are resident and not compressible away).
    private static var held: (blocks: [(ptr: UnsafeMutableRawPointer, bytes: Int)], bytes: Int)?
    /// Where the warning history stood, and what the process had available, when the allocation was made.
    private static var atHold: (index: Int, readings: [String: Any])?

    /// The footprint once it has stopped moving, with the plateau the system's lazy return of freed Metal buffers makes (a turn ends a moment before): the same wait
    /// `vision_load` uses after a free. Three equal reads 100 ms apart are not a settled state there (35 MB were still to be returned after them).
    private static func settle() async -> UInt64 { await MemoryBudget.settledFootprint(maxMs: 8000, stableReads: 20) }

    private static func readings() -> [String: Any] {
        ["footprintMB": MemoryBudget.mb(MemoryBudget.footprint()), "availableMB": MemoryBudget.mb(MemoryBudget.available())]
    }

    private static func state(_ llm: LocalLlamaProvider) async -> [String: Any] {
        var o = readings()
        o["projectorLoaded"] = llm.isVisionLoaded
        if let ctx = llm.context {
            let s = await ctx.checkpointSummary()
            o["checkpoints"] = s.checkpoints.map { ["kind": $0.kind.rawValue, "tokens": $0.tokens, "mb": MemoryBudget.mb($0.bytes)] as [String: Any] }
        } else { o["checkpoints"] = [] as [Any] }
        return o
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let llm = pipeline.llmManager.local
        // ckpt_warning: the provider's own handler, run to its end; readings and checkpoints before and after.
        h.register("ckpt_warning") { args in
            guard let limitS = args["timeout"] as? Double else { throw HarnessError("ckpt_warning needs timeout (the command's own limit in seconds)") }
            // After a hold the system may already have warned for it (the handler ran by itself): that warning is the one reported, the
            // handler is not run again on top of it. Otherwise the handler is run here, once, on the state the app is in.
            let natural = atHold.map { llm.warningHistory.count > $0.index } ?? false
            if !natural { _ = await settle() }
            let before = natural ? (atHold?.readings ?? readings()) : readings()
            let beforeState = await state(llm)
            let index = atHold?.index ?? llm.warningHistory.count
            let n0 = llm.memoryWarnings
            if !natural { await llm.handleMemoryWarningAndWait() }
            let detail = llm.warningHistory.count > index ? llm.warningHistory[index] : llm.lastWarningDetail
            let after = await state(llm)
            // What a free hands back reaches `os_proc_available_memory` when the allocator and Metal let go of it: read until the excess is
            // back (the script's own measure of what the shed freed) or the command's own limit (`timeout`) is reached.
            // The held allocation is let go as soon as the handler is done: while it is held the system keeps warning for it, and those warnings
            // are not what is measured here. Its bytes come back with it, so the shed's own are what rises beyond them.
            let heldMB = held.map { $0.bytes / 1_048_576 } ?? 0
            if let p = held { p.blocks.forEach { $0.ptr.deallocate() }; held = nil }
            atHold = nil
            let excessMB = (detail["excessMB"] as? Double) ?? 0
            let a0 = (before["availableMB"] as? Double) ?? 0
            let t0 = Date()
            while MemoryBudget.mb(MemoryBudget.available()) < a0 + Double(heldMB) + excessMB, Date().timeIntervalSince(t0) < limitS { try await Task.sleep(for: .milliseconds(50)) }
            return ["before": before, "beforeState": beforeState, "after": after, "settled": readings(), "returnedAfterS": (Date().timeIntervalSince(t0) * 10).rounded() / 10,
                    "settledLog": llm.settledLog, "warnings": llm.memoryWarnings - n0, "natural": natural, "releasedHeldMB": heldMB, "detail": detail] as [String: Any]
        }
        // ckpt_hold {mb}: holds `mb` MB of resident memory (replacing any held); 0 releases it.
        h.register("ckpt_hold") { args in
            let mb = (args["mb"] as? Int) ?? 0
            if mb > 0 { _ = await settle() }
            let before = readings()
            if let p = held { p.blocks.forEach { $0.ptr.deallocate() }; held = nil }
            atHold = nil
            if mb > 0 {
                // The hold is `mb` MB taken out of what the process has available. The rest of the process frees a few MB while the pages are
                // filled (allocator scavenging, buffers let go), so what the allocation took is read back and the shortfall is held too:
                // the footprint then sits `mb` MB over where it was, not `mb` MB less what drifted away meanwhile.
                var blocks: [(ptr: UnsafeMutableRawPointer, bytes: Int)] = []
                var total = 0
                let a0 = MemoryBudget.mb(MemoryBudget.available())
                var wantMB = Double(mb)
                for _ in 0..<8 where wantMB > 0 {
                    let bytes = Int(min(wantMB, Double(mb)).rounded(.up)) * 1_048_576
                    let p = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16384)
                    arc4random_buf(p, bytes)
                    blocks.append((p, bytes)); total += bytes
                    wantMB = Double(mb) - (a0 - MemoryBudget.mb(MemoryBudget.available()))
                }
                held = (blocks, total)
            }
            if mb > 0 { atHold = (llm.warningHistory.count, readings()) }
            return ["before": before, "after": readings(), "heldMB": held.map { $0.bytes / 1_048_576 } ?? 0] as [String: Any]
        }
        // ckpt_turn {audio}: one spoken turn (an injected recording), as `ctx_matrix` runs them.
        h.register("ckpt_turn") { args in
            guard let a = args["audio"] as? String else { throw HarnessError("ckpt_turn needs audio") }
            var r = try await HarnessCommandsContext.spokenTurn(pipeline, a, stallS: (args["timeout"] as? Double) ?? 60)
            // The turn's settled reading (`SettledExtra`) is taken within 2 s of its end and dropped when the next turn starts first: the next command
            // starts only once it is taken, so the plan the handler measures against holds the reading of every turn the script ran.
            while llm.debugSettlePending { try await Task.sleep(for: .milliseconds(20)) }
            r["state"] = await state(llm)
            r["warningHistory"] = llm.warningHistory
            return r
        }
    }
}
#endif
