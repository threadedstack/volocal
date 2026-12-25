#if DEBUG
import Foundation
import LlamaSwift

private let logger = VLog.logger("harness")

/// Carries a non-Sendable value into a detached probe task (a probe uses its objects from one thread at a time).
struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ v: T) { value = v }
}

/// C01 harness: `ctx_matrix{part, model, nCtx?, ...}`, the proof of the background-build mechanism and the baselines (context plan 4.4, 4.6).
///   - `part: "mechanism"`: at a small user-override size (`nCtx`, default 4096), per model: in-place trim with a position shift and the
///     notes inserted, a second sequence in a unified buffer, a second context on the same weights, the three swap ways, `seq_rm` back
///     to the system boundary, the prewarm boundary and its first-token gain, and (with a projector) the same for a prompt with an image.
///   - `part: "engine"`: at the loaded (automatic) size, the app's LLM parked: reading speed with the window full, checkpoint size and
///     copy/restore time for the four kinds, footprint with the window full on one sequence, with a second context and with a unified
///     build, reply speed on one sequence and on the unified buffer, stop latency of one prefill chunk alone and with STT running.
///   - `part: "turns"`: the app's own turns at the loaded size with the window full: first token and first audio of a normal turn, of
///     the turn that reads the whole window, and of a turn whose state was lost.
@MainActor
enum HarnessCommandsContext {
    static func install(pipeline: VoicePipeline) {
        Harness.shared.register("ctx_matrix") { args in
            switch (args["part"] as? String) ?? "mechanism" {
            case "mechanism": return try await mechanism(pipeline, args)
            case "engine": return try await engine(pipeline, args)
            case "turns": return try await turns(pipeline, args)
            default: throw HarnessError("ctx_matrix part: mechanism | engine | turns")
            }
        }
    }

    static func r1(_ x: Double) -> Double { (x * 10).rounded() / 10 }

    // MARK: - Probe text

    enum ProbeText {
        static let adjectives = ["small", "bright", "quiet", "old", "green", "heavy", "warm", "narrow", "late", "round"]
        static let nouns = ["lantern", "bridge", "river", "garden", "engine", "window", "market", "ladder", "violin", "harbor"]
        static let places = ["the north gate", "a wooden shed", "the old mill", "the station", "a quiet square", "the hill road"]

        /// Deterministic text of at least `tokens` tokens; the label makes every passage different.
        static func passage(_ label: String, tokens: Int, count: (String) -> Int) -> String {
            var s = ""
            var n = 0
            var i = 0
            while n < tokens {
                let sentence = "\(label) \(i): the \(adjectives[(i * 5 + label.count) % adjectives.count]) \(nouns[(i * 3) % nouns.count]) was seen near \(places[(i * 7) % places.count]). "
                n += count(sentence)
                s += sentence
                i += 1
            }
            return s
        }
    }

    /// The prompt of one probe, cut where the compaction step cuts it: system block, memory block, the exchanges a step covers,
    /// the exchanges that stay, the newest exchange, and the new user message with the generation prompt. All sizes come from `nCtx`.
    struct Segments {
        var sysText = "", memText = "", coveredText = "", keptText = "", lastText = "", queryText = "", notesText = ""
        var sys: [Int32] = [], mem: [Int32] = [], covered: [Int32] = [], kept: [Int32] = [], last: [Int32] = [], query: [Int32] = [], notes: [Int32] = []
        var addSpecial = false
        var original: [Int32] { sys + mem + covered + kept + last }
        var rebuilt: [Int32] { sys + mem + notes + kept + last }
        /// The history as the previous turn left it, before its newest exchange.
        var beforeLast: [Int32] { sys + mem + notes + kept }
        var json: [String: Any] {
            ["sys": sys.count, "mem": mem.count, "covered": covered.count, "kept": kept.count, "last": last.count, "query": query.count,
             "notes": notes.count, "original": original.count, "rebuilt": rebuilt.count]
        }
    }

    static func segments(pm: ProbeModel, template: ChatTemplate, nCtx: Int) throws -> Segments {
        func count(_ s: String) -> Int { pm.tokenize(s).count }
        let e = max(16, nCtx / 16)
        var msgs: [ChatMessage] = [ChatMessage(role: .system, content: "[[SYS]] You are Pip, a small voice companion. Answer briefly. [[MEM]] " + ProbeText.passage("memory", tokens: 24, count: count))]
        for k in 1...6 {
            msgs.append(ChatMessage(role: .user, content: "[[E\(k)]] " + ProbeText.passage("user\(k)", tokens: e / 2, count: count)))
            msgs.append(ChatMessage(role: .assistant, content: "[[A\(k)]] " + ProbeText.passage("reply\(k)", tokens: e / 2, count: count)))
        }
        msgs.append(ChatMessage(role: .user, content: "[[Q]] What did we talk about last? Answer in one short sentence."))
        let R = template.render(msgs, addGenerationPrompt: true, thinking: .off, continueFinalAssistant: false)
        func at(_ m: String) throws -> String.Index {
            guard let r = R.range(of: m) else { throw HarnessError("template render lost the marker \(m)") }
            return r.lowerBound
        }
        let iMem = try at("[[MEM]]"), i1 = try at("[[E1]]"), i3 = try at("[[E3]]"), i6 = try at("[[E6]]"), iQ = try at("[[Q]]")
        guard iMem < i1, i1 < i3, i3 < i6, i6 < iQ else { throw HarnessError("template rendered the markers out of order") }
        var s = Segments()
        s.addSpecial = template.addSpecial(forRendered: R)
        s.sysText = String(R[..<iMem]); s.memText = String(R[iMem..<i1]); s.coveredText = String(R[i1..<i3])
        s.keptText = String(R[i3..<i6]); s.lastText = String(R[i6..<iQ]); s.queryText = String(R[iQ...])
        s.notesText = "[[N]] " + ProbeText.passage("note", tokens: max(8, e / 2), count: count) + " "
        s.sys = pm.tokenize(s.sysText, addSpecial: s.addSpecial); s.mem = pm.tokenize(s.memText); s.covered = pm.tokenize(s.coveredText)
        s.kept = pm.tokenize(s.keptText); s.last = pm.tokenize(s.lastText); s.query = pm.tokenize(s.queryText); s.notes = pm.tokenize(s.notesText)
        return s
    }

    nonisolated static func contextParams(nCtx: Int, seqs: Int = 1, unified: Bool = false, swaFull: Bool? = nil) -> ContextInitParams {
        var p = ContextInitParams()
        p.nCtx = nCtx
        p.nSeqMax = seqs
        p.kvUnified = unified
        p.swaFull = swaFull
        return p
    }

    /// A section of a probe: its JSON, or `{error}` when a step throws, so one refused call never hides the others.
    nonisolated static func section(_ name: String, _ out: inout [String: Any], _ body: () throws -> [String: Any]) {
        do { out[name] = try body() } catch { out[name] = ["error": "\(error)"] }
    }

    nonisolated static func ms(_ t0: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 }
    nonisolated static func rounded(_ x: Double) -> Double { (x * 10).rounded() / 10 }

    // MARK: - mechanism

    static func mechanism(_ pipeline: VoicePipeline, _ args: [String: Any]) async throws -> Any {
        let path = try HarnessCommandsGGUF.resolve(args["model"] as? String)
        let nCtx = (args["nCtx"] as? Int) ?? 4096
        let gen = (args["reply"] as? Int) ?? 24
        let meta = try GGUFInfoStore.shared.metadata(path: path)
        let llm = pipeline.llmManager.local
        let mmproj = (args["mmproj"] as? String) ?? llm.visionPath ?? findProjector()
        return try await HarnessCommandsSampling.withActiveModelParked(pipeline: pipeline) {
            let pm = try ProbeModel(path: path)
            let sel = await GGUFTemplateRenderer.select(meta: meta) { pm.tokenize($0).count }
            let seg = try segments(pm: pm, template: sel.template, nCtx: nCtx)
            let box = UncheckedBox((pm, seg, sel.template))
            let vision: String? = (meta.arch == "qwen35" || (args["vision"] as? Bool) == true) ? mmproj : nil
            let out = try await Task.detached(priority: .userInitiated) { () -> UncheckedBox<[String: Any]> in
                let (pm, seg, template) = box.value
                var o = runMechanism(pm, seg: seg, template: template, nCtx: nCtx, gen: gen)
                if let vision {
                    var v: [String: Any] = [:]
                    section("vision", &v) { try runVision(pm, mmproj: vision, seg: seg, nCtx: nCtx, gen: gen) }
                    o["vision"] = v["vision"]
                } else {
                    o["vision"] = ["status": "notApplicable", "reason": "no projector for this model"]
                }
                return UncheckedBox(o)
            }.value
            var o = out.value
            o["model"] = (path as NSString).lastPathComponent
            o["arch"] = meta.arch
            o["template"] = sel.template.id
            o["nCtx"] = nCtx
            o["segments"] = seg.json
            o["weightsMB"] = MemoryBudget.mb(pm.weightsBytes)
            o["swaWindow"] = pm.swaWindow
            o["recurrent"] = pm.isRecurrent
            o["build"] = HarnessCommandsSampling.buildConfig
            o["prewarmBoundary"] = prewarmBoundary(pm, template: sel.template)
            return o
        }
    }

    /// The projector file next to a model in the container (`hf/<repo>/mmproj-*.gguf`).
    static func findProjector() -> String? {
        guard let e = FileManager.default.enumerator(at: ModelRegistry.modelsDirectory, includingPropertiesForKeys: nil) else { return nil }
        for case let u as URL in e where u.lastPathComponent.hasPrefix("mmproj") && u.pathExtension == "gguf" { return u.path }
        return nil
    }

    /// The two-render method on the loaded model's template: the same conversation with two user texts, through the render a turn uses.
    static func prewarmBoundary(_ pm: ProbeModel, template: ChatTemplate) -> [String: Any] {
        func render(_ u: String) -> String {
            template.render([ChatMessage(role: .system, content: "You are Pip."), ChatMessage(role: .user, content: "Hello."),
                             ChatMessage(role: .assistant, content: "Hi there."), ChatMessage(role: .user, content: u)],
                            addGenerationPrompt: true, thinking: .off, continueFinalAssistant: false)
        }
        let a = render(PrewarmBoundary.userTextA), b = render(PrewarmBoundary.userTextB)
        let add = template.addSpecial(forRendered: a)
        let res = PrewarmBoundary.analyze(renderA: a, renderB: b) { pm.tokenize($0, addSpecial: add) }
        return ["prefixChars": res.prefixText.count, "commonTokens": res.commonTokens, "prefixTokens": res.prefixTokens,
                "boundaryTokens": res.boundaryTokens, "exact": res.exact, "tail": String(res.prefixText.suffix(24))]
    }

    nonisolated static func runMechanism(_ pm: ProbeModel, seg: Segments, template: ChatTemplate, nCtx: Int, gen: Int) -> [String: Any] {
        var out: [String: Any] = [:]
        var findings = MechanismFindings()
        var swapsVerified: [SwapWay] = []
        let O = seg.original, N = seg.rebuilt, Q = seg.query
        var ref: [Int32] = []          // the reply to N + Q read from scratch: what every mechanism must reproduce
        var refGen = ProbeGeneration()

        // One context on one sequence: the reference, mechanism 1, the system trim, the prewarm gain, then mechanism 3 beside it.
        var c1: ProbeContext?
        section("single", &out) {
            let c = try pm.makeContext(contextParams(nCtx: nCtx))
            c1 = c
            c.clear()
            let rN = try c.read(N, seq: 0, from: 0)
            _ = try c.read(Q, seq: 0, from: N.count)
            refGen = try c.generate(seq: 0, from: N.count + Q.count, maxTokens: gen)
            ref = refGen.tokens
            return ["createdMB": c.createdMB, "nCtx": c.nCtx, "chunk": c.chunk, "canShift": c.canShift, "referenceTokens": ref.count,
                    "readTokens": N.count, "readMs": rounded(rN.ms), "readTokensPerSecond": rounded(rN.tokensPerSecond),
                    "firstTokenMs": rounded(refGen.firstTokenMs), "replyTokensPerSecond": rounded(refGen.decodeTokensPerSecond)]
        }
        guard let c1, !ref.isEmpty else { out["findings"] = ["error": "no reference reply"]; return out }

        // Mechanism 1: seq_rm of the covered exchanges, a position shift, the memory block's new notes inserted.
        section("inPlace", &out) {
            c1.clear()
            _ = try c1.read(O, seq: 0, from: 0)
            let a = seg.sys.count + seg.mem.count, b = a + seg.covered.count
            let t0 = DispatchTime.now().uptimeNanoseconds
            let removed = c1.seqRm(0, from: a, to: b)
            var shifted = false
            var identical = false
            var common = 0
            var readBack = 0
            if removed, c1.canShift {
                c1.seqAdd(0, from: b, delta: a + seg.notes.count - b)
                shifted = true
                _ = try c1.read(seg.notes, seq: 0, from: a)
                let trimMs = ms(t0)
                _ = try c1.read(Q, seq: 0, from: N.count)
                let g = try c1.generate(seq: 0, from: N.count + Q.count, maxTokens: gen)
                common = ProbeStats.commonTokens(g.tokens, ref)
                identical = g.tokens == ref
                readBack = seg.notes.count + Q.count
                findings.inPlaceWorks = identical
                return ["removeAccepted": removed, "shiftAccepted": shifted, "replyIdentical": identical, "commonTokens": common,
                        "replyTokens": g.tokens.count, "trimShiftInsertMs": rounded(trimMs), "tokensRead": readBack,
                        "positionMax": c1.seqPosMax(0), "expectedPositionMax": N.count + Q.count + g.tokens.count - 2]
            }
            return ["removeAccepted": removed, "shiftAccepted": shifted, "replyIdentical": false, "canShift": c1.canShift]
        }

        // seq_rm back to the end of the system block, then the rest read again.
        section("systemTrim", &out) {
            c1.clear()
            _ = try c1.read(O, seq: 0, from: 0)
            let at = seg.sys.count
            let t0 = DispatchTime.now().uptimeNanoseconds
            let ok = c1.seqRm(0, from: at, to: -1)
            guard ok else { return ["accepted": false] }
            let rm = ms(t0)
            let rest = Array(N[at...])
            let rd = try c1.read(rest, seq: 0, from: at)
            _ = try c1.read(Q, seq: 0, from: N.count)
            let g = try c1.generate(seq: 0, from: N.count + Q.count, maxTokens: gen)
            return ["accepted": true, "replyIdentical": g.tokens == ref, "commonTokens": ProbeStats.commonTokens(g.tokens, ref),
                    "removeMs": rounded(rm), "readBackTokens": rest.count, "readBackMs": rounded(rd.ms)]
        }

        // Prewarm: the first token of the turn that reads the newest exchange and the question, against the turn that finds the
        // exchange already read in the break.
        // Prewarm: the first token of the turn that reads the newest exchange and the question, against the turn that finds the
        // exchange already read in the break.
        section("prewarm", &out) {
            c1.clear()
            let base = seg.beforeLast
            _ = try c1.read(base, seq: 0, from: 0)
            guard let cp = c1.stateGet(0) else { throw ProbeError.decode(-1) }
            var without: [Double] = [], with: [Double] = []
            var identical = true
            for _ in 0..<3 {
                guard c1.stateSet(cp.data, into: 0) != nil else { throw ProbeError.decode(-2) }
                let r = try c1.read(seg.last + Q, seq: 0, from: base.count)
                let g = try c1.generate(seq: 0, from: base.count + seg.last.count + Q.count, maxTokens: 1)
                without.append(r.ms + g.firstTokenMs)
                guard c1.stateSet(cp.data, into: 0) != nil else { throw ProbeError.decode(-2) }
                _ = try c1.read(seg.last, seq: 0, from: base.count)            // the break
                let r2 = try c1.read(Q, seq: 0, from: base.count + seg.last.count)
                let g2 = try c1.generate(seq: 0, from: base.count + seg.last.count + Q.count, maxTokens: 1)
                with.append(r2.ms + g2.firstTokenMs)
                identical = identical && g.tokens == g2.tokens
            }
            return ["firstTokenWithoutPrewarmMs": ProbeStats.summary(without), "firstTokenWithPrewarmMs": ProbeStats.summary(with),
                    "gainMs": rounded(ProbeStats.percentile(without, 0.5) - ProbeStats.percentile(with, 0.5)), "sameFirstToken": identical,
                    "newestExchangeTokens": seg.last.count, "questionTokens": Q.count]
        }

        // Mechanism 3: a second context on the same weights, sized to the build, then its state copied into sequence 0.
        section("secondContext", &out) {
            let nB = ((N.count + Q.count + gen + c1.chunk + 255) / 256) * 256
            let fp0 = MemoryBudget.footprint()
            let cb = try pm.makeContext(contextParams(nCtx: nB))
            let fpCtx = MemoryBudget.footprint()
            cb.clear()
            let rd = try cb.read(N, seq: 0, from: 0)
            guard let snap = cb.stateGet(0) else { return ["built": true, "stateCopy": "get refused", "createdMB": cb.createdMB] }
            c1.clear()
            _ = try c1.read(O, seq: 0, from: 0)       // sequence 0 holds the live prompt while the build was made elsewhere
            guard let setMs = c1.stateSet(snap.data, into: 0) else {
                return ["built": true, "stateCopy": "set refused", "stateMB": rounded(Double(snap.data.count) / 1_048_576), "createdMB": cb.createdMB]
            }
            _ = try c1.read(Q, seq: 0, from: N.count)
            let g = try c1.generate(seq: 0, from: N.count + Q.count, maxTokens: gen)
            let ok = g.tokens == ref
            findings.secondContextWorks = ok
            if ok { swapsVerified.append(.contextStateCopy) }
            return ["nCtx": cb.nCtx, "createdMB": cb.createdMB, "footprintGrowthMB": MemoryBudget.mb(MemoryBudget.footprint() > fp0 ? MemoryBudget.footprint() - fp0 : 0),
                    "footprintAfterCreateMB": MemoryBudget.mb(fpCtx), "readTokensPerSecond": rounded(rd.tokensPerSecond), "readMs": rounded(rd.ms),
                    "stateMB": rounded(Double(snap.data.count) / 1_048_576), "stateGetMs": rounded(snap.ms), "stateSetMs": rounded(setMs),
                    "swapTotalMs": rounded(snap.ms + setMs), "turnBlockMs": rounded(setMs), "replyIdentical": ok,
                    "commonTokens": ProbeStats.commonTokens(g.tokens, ref)]
        }
        c1.clear()

        // Mechanism 2: a unified two-sequence context; the side sequence takes only the cells it uses.
        section("sharedCells", &out) {
            let uni = try pm.makeContext(contextParams(nCtx: nCtx, seqs: 2, unified: true, swaFull: pm.swaWindow > 0 ? true : nil))
            uni.clear()
            _ = try uni.read(O, seq: 0, from: 0)
            guard let cpO = uni.stateGet(0) else { throw ProbeError.decode(-1) }
            // A turn alone on sequence 0: the reply and its speed on the unified buffer.
            _ = try uni.read(Q, seq: 0, from: O.count)
            let alone = try uni.generate(seq: 0, from: O.count + Q.count, maxTokens: gen)
            guard uni.stateSet(cpO.data, into: 0) != nil else { throw ProbeError.decode(-2) }
            // The build on the side sequence while sequence 0 is full.
            let build = try uni.read(N, seq: 1, from: 0)
            let sideMax = uni.seqPosMax(1), mainMax = uni.seqPosMax(0)
            // A turn on sequence 0 afterwards: the same reply, and it read only the new message.
            let t0 = DispatchTime.now().uptimeNanoseconds
            let rq = try uni.read(Q, seq: 0, from: O.count)
            let during = try uni.generate(seq: 0, from: O.count + Q.count, maxTokens: gen)
            let turnMs = ms(t0)
            let reuseKept = during.tokens == alone.tokens && rq.done == Q.count
            var swaps: [[String: Any]] = []
            // Way 2: state copy from the side sequence into sequence 0.
            if let snap = uni.stateGet(1) {
                if let setMs = uni.stateSet(snap.data, into: 0) {
                    _ = try uni.read(Q, seq: 0, from: N.count)
                    let g = try uni.generate(seq: 0, from: N.count + Q.count, maxTokens: gen)
                    let ok = g.tokens == ref
                    if ok { swapsVerified.append(.stateCopy) }
                    swaps.append(["way": 2, "label": SwapWay.stateCopy.label, "verified": ok, "getMs": rounded(snap.ms), "setMs": rounded(setMs),
                                  "totalMs": rounded(snap.ms + setMs), "turnBlockMs": rounded(snap.ms + setMs), "stateMB": rounded(Double(snap.data.count) / 1_048_576)])
                } else { swaps.append(["way": 2, "verified": false, "reason": "set refused"]) }
            } else { swaps.append(["way": 2, "verified": false, "reason": "get refused"]) }
            // Way 1: llama_memory_seq_cp from the side sequence.
            uni.clearSeq(0)
            let t1 = DispatchTime.now().uptimeNanoseconds
            uni.seqCopy(from: 1, to: 0)
            let cpMs = ms(t1)
            uni.clearSeq(1)
            do {
                _ = try uni.read(Q, seq: 0, from: N.count)
                let g = try uni.generate(seq: 0, from: N.count + Q.count, maxTokens: gen)
                let ok = g.tokens == ref
                if ok { swapsVerified.append(.seqCopy) }
                swaps.append(["way": 1, "label": SwapWay.seqCopy.label, "verified": ok, "totalMs": rounded(cpMs), "turnBlockMs": rounded(cpMs),
                              "commonTokens": ProbeStats.commonTokens(g.tokens, ref)])
            }
            findings.sharedCellsWorks = reuseKept && build.done == N.count && !swapsVerified.filter({ $0 != .contextStateCopy }).isEmpty
            return ["createdMB": uni.createdMB, "nCtx": uni.nCtx, "nSeqMax": uni.nSeqMax, "unified": uni.unified, "swaFull": pm.swaWindow > 0,
                    "buildTokens": N.count, "buildMs": rounded(build.ms), "buildTokensPerSecond": rounded(build.tokensPerSecond),
                    "sidePositionMax": sideMax, "mainPositionMax": mainMax, "turnReuseKept": reuseKept, "turnTokensRead": rq.done, "turnMsWithJobResident": rounded(turnMs),
                    "replyTokensPerSecondUnified": rounded(alone.decodeTokensPerSecond), "replyTokensPerSecondSingle": rounded(refGen.decodeTokensPerSecond),
                    "firstTokenUnifiedMs": rounded(alone.firstTokenMs), "swaps": swaps, "checkpointMB": rounded(Double(cpO.data.count) / 1_048_576), "checkpointGetMs": rounded(cpO.ms)]
        }

        let chosen = BuildMechanism.choose(findings)
        let way = SwapWay.choose(verified: swapsVerified)
        out["findings"] = ["inPlaceWorks": findings.inPlaceWorks, "sharedCellsWorks": findings.sharedCellsWorks, "secondContextWorks": findings.secondContextWorks,
                           "swapWaysVerified": swapsVerified.map(\.rawValue).sorted()]
        out["verdict"] = ["mechanism": chosen?.rawValue ?? NSNull(), "mechanismLabel": chosen?.label ?? "none",
                          "swapWay": way?.rawValue ?? NSNull(), "swapLabel": way?.label ?? "none",
                          "trimAccepted": findings.inPlaceWorks, "systemTrimAccepted": ((out["systemTrim"] as? [String: Any])?["accepted"] as? Bool) ?? false,
                          "proven": chosen != nil]
        return out
    }

    // MARK: - mechanism, with an image

    nonisolated static func gradientImage(_ side: Int) -> VisionImage {
        var rgb = Data(count: side * side * 3)
        rgb.withUnsafeMutableBytes { p in
            for y in 0..<side { for x in 0..<side {
                let i = (y * side + x) * 3
                p[i] = UInt8(truncatingIfNeeded: x * 255 / side); p[i + 1] = UInt8(truncatingIfNeeded: y * 255 / side); p[i + 2] = UInt8(truncatingIfNeeded: (x ^ y) & 255)
            } }
        }
        return VisionImage(width: side, height: side, rgb: rgb)
    }

    nonisolated static func runVision(_ pm: ProbeModel, mmproj: String, seg: Segments, nCtx: Int, gen: Int) throws -> [String: Any] {
        let uni = try pm.makeContext(contextParams(nCtx: nCtx, seqs: 2, unified: true, swaFull: pm.swaWindow > 0 ? true : nil))
        let v = try VisionContext.load(mmprojPath: mmproj, model: pm.model, nThreads: ContextInitParams().resolvedThreads().batch)
        defer { v.free() }
        try v.checkUBatch(uni.chunk)
        let image = gradientImage(VisionImageSize.request)
        let text = seg.sysText + seg.memText + MediaMarker.current + seg.notesText + seg.keptText + seg.lastText
        let pc = try v.tokenize(text: text, addSpecial: seg.addSpecial, images: [image])
        let Q = seg.query
        var o: [String: Any] = ["imageTokens": pc.imageTokens, "textTokens": pc.textTokens, "image": "\(image.width)x\(image.height)"]
        // Reference: the prompt with the image read on sequence 0 from scratch; the first decode includes the encode.
        uni.clear()
        v.dropCache()
        let first = try uni.readChunks(pc, vision: v, seq: 0, from: 0)
        let total = first.nPast
        _ = try uni.read(Q, seq: 0, from: total)
        let ref = try uni.generate(seq: 0, from: total + Q.count, maxTokens: gen)
        uni.clearSeq(0)
        let cached = try uni.readChunks(pc, vision: v, seq: 0, from: 0)
        o["imageFirstDecodeMs"] = rounded(first.imageMs.first ?? 0)
        o["imageCachedDecodeMs"] = rounded(cached.imageMs.first ?? 0)
        o["imageEncodeMs"] = rounded(max(0, (first.imageMs.first ?? 0) - (cached.imageMs.first ?? 0)))
        o["promptMs"] = rounded(first.ms)
        o["promptMsCached"] = rounded(cached.ms)
        // The job on the side sequence while sequence 0 holds the conversation; a turn after it keeps its reuse.
        uni.clear()
        _ = try uni.read(seg.original, seq: 0, from: 0)
        guard let cpO = uni.stateGet(0) else { throw ProbeError.decode(-1) }
        _ = try uni.read(Q, seq: 0, from: seg.original.count)
        let alone = try uni.generate(seq: 0, from: seg.original.count + Q.count, maxTokens: gen)
        guard uni.stateSet(cpO.data, into: 0) != nil else { throw ProbeError.decode(-2) }
        let side = try uni.readChunks(pc, vision: v, seq: 1, from: 0)
        let rq = try uni.read(Q, seq: 0, from: seg.original.count)
        let during = try uni.generate(seq: 0, from: seg.original.count + Q.count, maxTokens: gen)
        o["sideBuildMs"] = rounded(side.ms)
        o["sideImageDecodeMs"] = rounded(side.imageMs.first ?? 0)
        o["turnReuseKept"] = during.tokens == alone.tokens && rq.done == Q.count
        // The swap ways with an image in the prompt.
        var ways: [[String: Any]] = []
        uni.clearSeq(0)
        let t0 = DispatchTime.now().uptimeNanoseconds
        uni.seqCopy(from: 1, to: 0)
        let cp = ms(t0)
        _ = try uni.read(Q, seq: 0, from: side.nPast)
        let g1 = try uni.generate(seq: 0, from: side.nPast + Q.count, maxTokens: gen)
        ways.append(["way": 1, "verified": g1.tokens == ref.tokens, "totalMs": rounded(cp), "commonTokens": ProbeStats.commonTokens(g1.tokens, ref.tokens)])
        if let snap = uni.stateGet(1), let setMs = uni.stateSet(snap.data, into: 0) {
            _ = try uni.read(Q, seq: 0, from: side.nPast)
            let g2 = try uni.generate(seq: 0, from: side.nPast + Q.count, maxTokens: gen)
            ways.append(["way": 2, "verified": g2.tokens == ref.tokens, "totalMs": rounded(snap.ms + setMs), "stateMB": rounded(Double(snap.data.count) / 1_048_576)])
        } else { ways.append(["way": 2, "verified": false, "reason": "state copy refused"]) }
        o["swaps"] = ways
        o["status"] = "measured"
        return o
    }

    // MARK: - engine (the loaded size)

    static func engine(_ pipeline: VoicePipeline, _ args: [String: Any]) async throws -> Any {
        let llm = pipeline.llmManager.local
        guard llm.isModelLoaded, let loaded = llm.loadReport, let path = ModelRegistry.llmModelPath else { throw HarnessError("ctx_matrix engine: load the model first (select_model)") }
        let nCtx = loaded.nCtx
        let gen = (args["reply"] as? Int) ?? 32
        let audio = args["audio"] as? String
        let meta = try GGUFInfoStore.shared.metadata(path: path)
        return try await HarnessCommandsSampling.withActiveModelParked(pipeline: pipeline) {
            let pm = try ProbeModel(path: path)
            let sel = await GGUFTemplateRenderer.select(meta: meta) { pm.tokenize($0).count }
            let seg = try segments(pm: pm, template: sel.template, nCtx: 1024)
            let peak = HarnessCommandsSampling.FootprintPeak()
            let sampler = Task.detached { while !Task.isCancelled { peak.note(MemoryBudget.footprint()); try? await Task.sleep(for: .milliseconds(50)) } }
            defer { sampler.cancel() }
            let box = UncheckedBox((pm, seg))
            let fp0 = MemoryBudget.footprint()
            var out: [String: Any] = ["model": (path as NSString).lastPathComponent, "arch": meta.arch, "nCtx": nCtx, "build": HarnessCommandsSampling.buildConfig,
                                      "footprintParkedMB": MemoryBudget.mb(fp0), "weightsMB": MemoryBudget.mb(pm.weightsBytes)]
            // The probe's heavy part runs off the main actor; the STT stop trials run beside it from here.
            let phase1 = try await Task.detached(priority: .userInitiated) { () -> UncheckedBox<(dict: [String: Any], buf: [UInt8], fill: [Int32])> in
                let (pm, seg) = box.value
                return UncheckedBox(try runEngineSingle(pm, seg: seg, nCtx: nCtx, gen: gen))
            }.value
            out.merge(phase1.value.dict) { $1 }
            var buf: [UInt8]? = phase1.value.buf
            let fill = phase1.value.fill
            // Unified buffer at the full size: sequence 0 restored from the single-sequence state, the build beside it, then the stop trials.
            let boxU = UncheckedBox((pm, seg, fill))
            let uniBox = UncheckedBox(buf)
            buf = nil
            // The unified phase raises the gate when its second set of trials starts; the injection then plays beside them.
            let sttTask = Task { @MainActor in
                while !Self.sttGate.isSet { try? await Task.sleep(for: .milliseconds(20)) }
                if let audio { _ = try? await HarnessCommands.injectAudio(pipeline: pipeline, rel: audio) }
            }
            let phase2 = try await Task.detached(priority: .userInitiated) { () -> UncheckedBox<[String: Any]> in
                let (pm, seg, fill) = boxU.value
                return UncheckedBox(try runEngineUnified(pm, seg: seg, nCtx: nCtx, gen: gen, fill: fill, saved: uniBox.value, sttGate: Self.sttGate, expectSTT: audio != nil))
            }.value
            Self.sttGate.set()
            await sttTask.value
            Self.sttGate.clear()
            out.merge(phase2.value) { $1 }
            out["footprintPeakMB"] = MemoryBudget.mb(peak.value)
            out["footprintPeakOverParkedMB"] = MemoryBudget.mb(peak.value > fp0 ? peak.value - fp0 : 0)
            out["availableMB"] = MemoryBudget.mb(MemoryBudget.available())
            return out
        }
    }

    nonisolated(unsafe) static let sttGate = ProbeStop()

    /// Text of `tokens` tokens as ids (the window fill): passage text tokenised in one go.
    nonisolated static func fillTokens(_ pm: ProbeModel, _ tokens: Int) -> [Int32] {
        var out: [Int32] = []
        var i = 0
        while out.count < tokens {
            out += pm.tokenize(ProbeText.passage("fill\(i)", tokens: 2000, count: { pm.tokenize($0).count }))
            i += 1
        }
        return Array(out.prefix(tokens))
    }

    /// The single-sequence context at the loaded size: filled to the trigger of 4.4, with the four checkpoint kinds, a second context
    /// building beside it, reply speed. Returns the evidence, the full-depth state (for the unified context) and the fill.
    nonisolated static func runEngineSingle(_ pm: ProbeModel, seg: Segments, nCtx: Int, gen: Int) throws -> (dict: [String: Any], buf: [UInt8], fill: [Int32]) {
        var o: [String: Any] = [:]
        // The build size is a fifth of the window for the probe (the plan's worked example has it at 18%); the fill leaves room for it
        // and for one exchange's worth of reply.
        let B = nCtx / 5
        let F = nCtx - B - nCtx / 32
        let fp0 = MemoryBudget.footprint()
        let c = try pm.makeContext(contextParams(nCtx: nCtx))
        o["single"] = ["createdMB": c.createdMB, "nCtx": c.nCtx, "chunk": c.chunk, "footprintAfterCreateMB": MemoryBudget.mb(MemoryBudget.footprint())]
        let fill = fillTokens(pm, F)
        let u = max(1, nCtx / 64)                       // one user turn's worth, for the turn / frame checkpoint boundaries
        let sysDepth = min(seg.sys.count, F)
        let marks: [(String, Int)] = [("system", sysDepth), ("rolling", F - 2 * u), ("turn", F - u), ("beforeLastFrame", F)]
        var pos = 0
        var bands: [[String: Any]] = []
        var checkpoints: [[String: Any]] = []
        var lastBuf: [UInt8] = []
        let tFill = DispatchTime.now().uptimeNanoseconds
        for (kind, depth) in marks {
            if depth > pos {
                let rd = try c.read(Array(fill[pos..<depth]), seq: 0, from: pos)
                bands.append(["from": pos, "to": depth, "tokensPerSecond": rounded(rd.tokensPerSecond), "maxChunkMs": rounded(rd.maxChunkMs)])
                pos = depth
            }
            guard let snap = c.stateGet(0) else { checkpoints.append(["kind": kind, "tokens": pos, "error": "get refused"]); continue }
            var row: [String: Any] = ["kind": kind, "tokens": pos, "mb": rounded(Double(snap.data.count) / 1_048_576), "getMs": rounded(snap.ms),
                                      "footprintMB": MemoryBudget.mb(MemoryBudget.footprint())]
            // Restore: whole sequence emptied and the state set back (the sequence ends where it was).
            if let setMs = c.stateSet(snap.data, into: 0) { row["restoreMs"] = rounded(setMs) } else { row["restoreMs"] = NSNull(); row["error"] = "set refused" }
            checkpoints.append(row)
            if kind == "beforeLastFrame" { lastBuf = snap.data }
        }
        o["fill"] = ["tokens": F, "buildTokens": B, "ms": rounded(ms(tFill)), "bands": bands]
        o["readTokensPerSecondFull"] = bands.last?["tokensPerSecond"] ?? 0
        o["checkpoints"] = checkpoints
        o["footprintFullSingleMB"] = MemoryBudget.mb(MemoryBudget.footprint())
        o["footprintFullSingleOverParkedMB"] = MemoryBudget.mb(MemoryBudget.footprint() > fp0 ? MemoryBudget.footprint() - fp0 : 0)
        // A normal turn with reuse at the full window: only the question is read; reply speed at depth.
        let rq = try c.read(seg.query, seq: 0, from: pos)
        let g = try c.generate(seq: 0, from: pos + seg.query.count, maxTokens: gen)
        o["turnAtFullWindow"] = ["tokensRead": seg.query.count, "readMs": rounded(rq.ms), "firstTokenMs": rounded(rq.ms + g.firstTokenMs),
                                 "replyTokensPerSecond": rounded(g.decodeTokensPerSecond)]
        // Mechanism 3 at full size: a second context sized to the build, building beside the full sequence 0.
        let nB = ((B + seg.query.count + gen + c.chunk + 255) / 256) * 256
        let fpBefore = MemoryBudget.footprint()
        let cb = try pm.makeContext(contextParams(nCtx: nB))
        let build = fillTokens(pm, B)
        let rb = try cb.read(build, seq: 0, from: 0)
        let fpWith = MemoryBudget.footprint()
        o["secondContextAtFull"] = ["nCtx": cb.nCtx, "createdMB": cb.createdMB, "buildTokens": B, "buildMs": rounded(rb.ms),
                                    "readTokensPerSecond": rounded(rb.tokensPerSecond), "footprintMB": MemoryBudget.mb(fpWith),
                                    "growthOverFullSingleMB": MemoryBudget.mb(fpWith > fpBefore ? fpWith - fpBefore : 0)]
        return (o, lastBuf, fill)
    }

    /// The unified two-sequence context at the loaded size: the single-sequence state of the full window restored into sequence 0,
    /// a build of `n/5` tokens on sequence 1, footprint, reply speed, and the stop latency of one prefill chunk alone and with STT.
    nonisolated static func runEngineUnified(_ pm: ProbeModel, seg: Segments, nCtx: Int, gen: Int, fill: [Int32], saved: [UInt8]?, sttGate: ProbeStop, expectSTT: Bool) throws -> [String: Any] {
        var o: [String: Any] = [:]
        let B = nCtx / 5
        let F = fill.count
        let fp0 = MemoryBudget.footprint()
        let uni = try pm.makeContext(contextParams(nCtx: nCtx, seqs: 2, unified: true, swaFull: pm.swaWindow > 0 ? true : nil))
        var restored = false
        if let saved, let setMs = uni.stateSet(saved, into: 0) { restored = true; o["restoreIntoUnifiedMs"] = rounded(setMs) }
        if !restored { _ = try uni.read(fill, seq: 0, from: 0) }
        o["restoredFromSingle"] = restored
        let fpFull = MemoryBudget.footprint()
        o["unifiedCreatedMB"] = uni.createdMB
        o["footprintFullUnifiedMB"] = MemoryBudget.mb(fpFull)
        let build = fillTokens(pm, B)
        let stop = ProbeStop()
        let rb = try uni.read(build, seq: 1, from: 0)
        let fpBuild = MemoryBudget.footprint()
        o["buildOnUnified"] = ["tokens": B, "ms": rounded(rb.ms), "tokensPerSecond": rounded(rb.tokensPerSecond), "maxChunkMs": rounded(rb.maxChunkMs),
                               "footprintMB": MemoryBudget.mb(fpBuild), "growthOverFullUnifiedMB": MemoryBudget.mb(fpBuild > fpFull ? fpBuild - fpFull : 0),
                               "sidePositionMax": uni.seqPosMax(1), "mainPositionMax": uni.seqPosMax(0), "growthOverParkedMB": MemoryBudget.mb(fpBuild > fp0 ? fpBuild - fp0 : 0)]
        // Reply speed on the unified buffer at depth, for the same question the single context answered.
        let rq = try uni.read(seg.query, seq: 0, from: F)
        let g = try uni.generate(seq: 0, from: F + seg.query.count, maxTokens: gen)
        o["turnAtFullWindowUnified"] = ["tokensRead": seg.query.count, "readMs": rounded(rq.ms), "firstTokenMs": rounded(rq.ms + g.firstTokenMs),
                                        "replyTokensPerSecond": rounded(g.decodeTokensPerSecond)]
        // Stop latency of one prefill chunk on the side sequence: the flag is set partway through a chunk, the read returns at the
        // chunk boundary; latency = return time minus the time the flag was set.
        func trials(_ n: Int) throws -> [Double] {
            var lat: [Double] = []
            let probe = Array(build.prefix(max(uni.chunk * 6, uni.chunk)))
            let chunkMs = max(1, rb.maxChunkMs)
            for i in 0..<n {
                uni.clearSeq(1)
                stop.clear()
                let delay = chunkMs * (0.35 + 0.6 * Double(i % 3)) / 1000
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { stop.set() }
                let r = try uni.read(probe, seq: 1, from: 0, stop: stop)
                let back = DispatchTime.now().uptimeNanoseconds
                if r.stopped, stop.setTime > 0 { lat.append(Double(back &- stop.setTime) / 1e6) }
            }
            return lat
        }
        let alone = try trials(6)
        o["stopAlone"] = ProbeStats.summary(alone).merging(["chunkTokens": uni.chunk, "chunkMs": rounded(rb.maxChunkMs)]) { $1 }
        if expectSTT {
            sttGate.set()              // the STT injection starts now and runs while the trials do
            Thread.sleep(forTimeInterval: 1.0)   // the recogniser is already working before the first flag (injection ramp)
            let withSTT = try trials(6)
            o["stopWithSTT"] = ProbeStats.summary(withSTT).merging(["chunkTokens": uni.chunk]) { $1 }
        } else {
            o["stopWithSTT"] = ["status": "no audio given"]
        }
        return o
    }

    // MARK: - turns (the app's own turns at the loaded size)

    static func turns(_ pipeline: VoicePipeline, _ args: [String: Any]) async throws -> Any {
        let llm = pipeline.llmManager.local
        guard llm.isModelLoaded, let ctx = llm.context, let loaded = llm.loadReport else { throw HarnessError("ctx_matrix turns: model not loaded") }
        let n = loaded.nCtx
        let reuseTurns = (args["reuseTurns"] as? Int) ?? 3
        var o: [String: Any] = ["nCtx": n, "model": pipeline.llmManager.loadedModelID ?? "", "arch": llm.ggufMeta?.arch ?? "", "build": HarnessCommandsSampling.buildConfig]
        // The history window follows the loaded size: the turn fitter on main cuts to the window itself.
        llm.historyWindow.maxTurns = n
        llm.historyWindow.maxTokens = n
        // Fill the history to what the window holds: exchanges of fixed text until the tokens match, leaving room for the system block
        // and the reply.
        let want = max(0, n - llm.maxTokens - 600)
        var msgs: [(ConversationMessage.Role, String)] = []
        var tokens = 0
        var i = 0
        let per = max(16, n / 256)
        while tokens < want {
            let u = ProbeText.passage("history user \(i)", tokens: per, count: { ctx.tokenCountNow($0) })
            let a = ProbeText.passage("history reply \(i)", tokens: per, count: { ctx.tokenCountNow($0) })
            msgs.append((.user, u)); msgs.append((.assistant, a))
            tokens += ctx.tokenCountNow(u) + ctx.tokenCountNow(a) + 8
            i += 1
        }
        pipeline.debugSeedHistory(msgs)
        o["seededExchanges"] = i
        o["seededTokens"] = tokens
        var rows: [String: Any] = [:]
        // 1. The turn that reads the whole window (first turn after the seed: nothing resident).
        await ctx.invalidateKV(); await ctx.discardCheckpoints()
        rows["turnFullRead"] = try await measuredTurn(pipeline, "What did we talk about most recently? One short sentence.")
        // 2. Normal turns with reuse at the full window.
        var reuse: [[String: Any]] = []
        for k in 0..<reuseTurns { reuse.append(try await measuredTurn(pipeline, "Tell me one small thing about number \(k + 1), in one short sentence.")) }
        rows["turnReuse"] = reuse
        rows["turnReuseSummary"] = ["firstTokenMs": ProbeStats.summary(reuse.compactMap { $0["firstTokenMs"] as? Double }),
                                    "firstAudioMs": ProbeStats.summary(reuse.compactMap { $0["firstAudioMs"] as? Double })]
        // 3. A turn that has lost its state: memory emptied and the checkpoints gone, as after a memory warning.
        await ctx.invalidateKV(); await ctx.discardCheckpoints()
        rows["turnLostState"] = try await measuredTurn(pipeline, "And one more small thing, in one short sentence.")
        o["turns"] = rows
        o["checkpointMB"] = Double(await ctx.checkpointBytes) / 1_048_576
        o["footprintMB"] = MemoryBudget.mb(MemoryBudget.footprint())
        pipeline.resetChat()
        return o
    }

    /// One real turn through the pipeline (injected utterance, TTS captured): first token, first audio and what the prompt read.
    static func measuredTurn(_ pipeline: VoicePipeline, _ text: String) async throws -> [String: Any] {
        let llm = pipeline.llmManager.local
        let a = pipeline.sharedAudio
        a.startCapture()
        a.resetPlaybackStats()
        let t0 = CFAbsoluteTimeGetCurrent()
        pipeline.debugInjectUtterance(text)
        let start = Date()
        try await Task.sleep(for: .milliseconds(300))
        while Date().timeIntervalSince(start) < 300 {
            if pipeline.state == .listening || pipeline.state == .idle { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let cap = a.stopCapture()
        let st = llm.lastPrefix
        return ["firstAudioMs": r1(((cap.chunks.first?.t ?? t0) - t0) * 1000), "firstTokenMs": r1(llm.lastTTFTms), "wallS": r1(CFAbsoluteTimeGetCurrent() - t0),
                "promptTokens": st?.tokens ?? 0, "mode": st?.mode.rawValue ?? "", "reused": st?.reused ?? 0, "prefillMs": r1(st?.ms ?? 0),
                "readTokensPerSecond": r1((st?.ms ?? 0) > 0 ? Double((st?.tokens ?? 0) - (st?.reused ?? 0)) / ((st?.ms ?? 1) / 1000) : 0),
                "historyKept": llm.lastHistoryKept, "reason": llm.lastReason]
    }
}
#endif
