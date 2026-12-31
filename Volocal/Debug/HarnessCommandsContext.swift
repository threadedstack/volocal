#if DEBUG
import Foundation
import CryptoKit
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
        // Removes the staged full-depth state file (the script calls it on every path out of a part that wrote or used it).
        Harness.shared.register("ctx_state_delete") { args in
            let name = (args["file"] as? String) ?? "harness/c01-state.bin"
            let url = HarnessCommandsDownload.documents.appendingPathComponent(name)
            let existed = FileManager.default.fileExists(atPath: url.path)
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: identityURL(url))
            return ["file": name, "existed": existed, "exists": FileManager.default.fileExists(atPath: url.path)] as [String: Any]
        }
        // The staged state file: its size and what it was written for (nothing when there is none).
        Harness.shared.register("ctx_state_info") { args in
            let name = (args["file"] as? String) ?? "harness/c01-state.bin"
            let url = HarnessCommandsDownload.documents.appendingPathComponent(name)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
            let id = (try? Data(contentsOf: identityURL(url))).flatMap { try? JSONSerialization.jsonObject(with: $0) }
            return ["file": name, "exists": bytes != nil, "bytes": bytes ?? 0, "mb": MemoryBudget.mb(UInt64(bytes ?? 0)), "identity": id ?? NSNull()] as [String: Any]
        }
        Harness.shared.register("ctx_models") { _ in ["models": installedModels()] }
        // The identity of the installed build: SHA-256 over every regular file of the .app (paths sorted, each with its own hash), the
        // same digest scripts compute over the build they just made.
        Harness.shared.register("build_identity") { _ in
            let root = Bundle.main.bundleURL.resolvingSymlinksInPath()
            guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { throw HarnessError("cannot read the bundle") }
            var lines: [String] = []
            for case let u as URL in e where (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                guard let data = try? Data(contentsOf: u, options: .mappedIfSafe) else { throw HarnessError("cannot read \(u.path)") }
                let rel = "." + u.resolvingSymlinksInPath().path.dropFirst(root.path.count)
                lines.append("\(rel) " + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\n")
            }
            let all = lines.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }.joined()
            return ["sha256": SHA256.hash(data: Data(all.utf8)).map { String(format: "%02x", $0) }.joined(), "files": lines.count, "config": HarnessCommandsSampling.buildConfig] as [String: Any]
        }
        Harness.shared.register("ctx_matrix") { args in
            switch (args["part"] as? String) ?? "probe" {
            case "probe": return try await probe(pipeline, args)
            case "turns": return try await turns(pipeline, args)
            default: throw HarnessError("ctx_matrix part: probe | turns")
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
        /// The model's own saved context params (batch sizes, KV types, flash attention); a probe changes only the cell count and the sequences.
        var base = ContextInitParams()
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

    nonisolated static func contextParams(nCtx: Int, base: ContextInitParams = ContextInitParams(), seqs: Int = 1, unified: Bool = false, swaFull: Bool? = nil) -> ContextInitParams {
        var p = base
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

    /// The model of a command: `file` (a catalog file name, resolved like the app does) or `model` (harness path spec). A file that is
    /// not on the phone fails here with its name.
    static func resolveModel(_ args: [String: Any]) throws -> (path: String, file: String, projector: String?, hasProjector: Bool) {
        if let file = args["file"] as? String {
            let r = ModelResolver.resolve(file)
            guard let path = r.path else { throw HarnessError("model \(file) is not on the phone (catalog entry: \(r.entry?.displayName ?? "none"))") }
            let proj = r.entry?.mmproj.flatMap { ModelFileStore.shared.locate(file: $0.hfFilename) }
            return (path, r.id, proj, r.entry?.mmproj != nil)
        }
        let path = try HarnessCommandsGGUF.resolve(args["model"] as? String)
        return (path, (path as NSString).lastPathComponent, findProjector(), false)
    }

    static func requireIsolatedMic(_ pipeline: VoicePipeline) throws {
        guard pipeline.sharedAudio.bridge.micIsolated else { throw HarnessError("ctx_matrix needs mic_isolate on: room sound must not start a turn during a probe") }
    }

    /// Mechanism sections for one model on probe weights already loaded (part of `probe`).
    static func mechanismBody(_ pm: ProbeModel, meta: GGUFMetadata, m: (path: String, file: String, projector: String?, hasProjector: Bool),
                              nCtx: Int, gen: Int, base: ContextInitParams) async throws -> [String: Any] {
        let sel = await GGUFTemplateRenderer.select(meta: meta) { pm.tokenize($0).count }
        var seg = try segments(pm: pm, template: sel.template, nCtx: nCtx)
        seg.base = base
        let box = UncheckedBox((pm, seg, sel.template))
        let vision: String?? = m.hasProjector ? .some(m.projector) : nil
        let out = try await Task.detached(priority: .userInitiated) { () -> UncheckedBox<[String: Any]> in
            let (pm, seg, template) = box.value
            var o = runMechanism(pm, seg: seg, template: template, nCtx: nCtx, gen: gen)
            if let vision {
                var v: [String: Any] = [:]
                section("vision", &v) {
                    guard let projector = vision else { throw HarnessError("the projector of this model is not on the phone") }
                    // The prompt with an image sits beside the conversation in a shared buffer: runVision sizes the cells from the measured tokens.
                    return try runVision(pm, mmproj: projector, seg: seg, nCtx: nCtx, gen: gen)
                }
                o["vision"] = v["vision"]
            } else {
                o["vision"] = ["status": "notApplicable", "reason": "the catalog gives this model no projector"]
            }
            return UncheckedBox(o)
        }.value
        var o = out.value
        o["model"] = (m.path as NSString).lastPathComponent
        o["arch"] = meta.arch
        o["template"] = sel.template.id
        o["nCtx"] = nCtx
        o["contextParams"] = base.json
        o["segments"] = seg.json
        o["weightsMB"] = MemoryBudget.mb(pm.weightsBytes)
        o["swaWindow"] = pm.swaWindow
        o["recurrent"] = pm.isRecurrent
        o["build"] = HarnessCommandsSampling.buildConfig
        o["prewarmBoundary"] = prewarmBoundary(pm, template: sel.template)
        return o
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
            let c = try pm.makeContext(contextParams(nCtx: nCtx, base: seg.base))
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
                // The criterion of 4.4: the change of sequence 0 is accepted and leaves the positions as the new prompt has them.
                // The reply is compared with a fresh prefill as evidence of the state it leaves, not as the criterion.
                let positionsOK = c1.seqPosMin(0) == 0 && c1.seqPosMax(0) == N.count + Q.count - 1
                let g = try c1.generate(seq: 0, from: N.count + Q.count, maxTokens: gen)
                common = ProbeStats.commonTokens(g.tokens, ref)
                identical = g.tokens == ref
                readBack = seg.notes.count + Q.count
                findings.inPlaceWorks = removed && shifted && positionsOK
                return ["removeAccepted": removed, "shiftAccepted": shifted, "positionsAsFreshPrompt": positionsOK, "replyIdentical": identical,
                        "commonTokens": common, "replyTokens": g.tokens.count, "trimShiftInsertMs": rounded(trimMs), "tokensRead": readBack,
                        "positionMin": c1.seqPosMin(0), "positionMax": c1.seqPosMax(0), "expectedPositionMax": N.count + Q.count - 1]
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
            let cb = try pm.makeContext(contextParams(nCtx: nB, base: seg.base))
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
            let uni = try pm.makeContext(contextParams(nCtx: nCtx, base: seg.base, seqs: 2, unified: true, swaFull: pm.swaWindow > 0 ? true : nil))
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
        let v = try VisionContext.load(mmprojPath: mmproj, model: pm.model, nThreads: ContextInitParams().resolvedThreads().batch)
        defer { v.free() }
        let image = gradientImage(VisionImageSize.request)
        let text = seg.sysText + seg.memText + MediaMarker.current + seg.notesText + seg.keptText + seg.lastText
        let pc = try v.tokenize(text: text, addSpecial: seg.addSpecial, images: [image])
        let Q = seg.query
        // The cells both sequences need at once, from measured token counts: the conversation, the question and the reply on sequence 0,
        // the prompt with its image on the side sequence, one chunk of slack; rounded up to the 256 llama pads a context to.
        let need = seg.original.count + Q.count + gen + KVEntries.cells(pc.entries) + Q.count + gen + 128
        let cells = max(nCtx, ((need + 255) / 256) * 256)
        let uni = try pm.makeContext(contextParams(nCtx: cells, base: seg.base, seqs: 2, unified: true, swaFull: pm.swaWindow > 0 ? true : nil))
        try v.checkUBatch(uni.chunk)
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

    /// STT-trial gates: the unified phase asks for the injection, the main actor starts it and says when it began and ended.
    nonisolated(unsafe) static let sttRequest = ProbeStop()
    nonisolated(unsafe) static let sttStarted = ProbeStop()
    nonisolated(unsafe) static let sttEnded = ProbeStop()

    // Test sizing, named here and nowhere else: one fill exchange is two spoken sentences each way (about the plan's example
    // exchange of 200 tokens); a note is a fifth of an exchange and a break gives 8 s of reading. The last two are the plan's
    // worked-example values (4.4); C04 replaces them with the measured note size and break time.
    nonisolated static let exchangeSentenceTokens = 90
    nonisolated static let planExampleNoteDivisor = 5
    nonisolated static let planExampleBreakSeconds = 8.0

    /// Fill exchanges as token ids: `count` of them, each its own text. `e` is their mean measured size.
    nonisolated static func fillExchanges(_ pm: ProbeModel, count: Int, startingAt first: Int = 0) -> [[Int32]] {
        (first..<(first + count)).map { i in
            pm.tokenize(ProbeText.passage("fill user \(i)", tokens: exchangeSentenceTokens, count: { pm.tokenize($0).count }) +
                        ProbeText.passage("fill reply \(i)", tokens: exchangeSentenceTokens, count: { pm.tokenize($0).count }))
        }
    }

    /// The trigger of 4.4 for a window of `n` cells: `H = n − sys − R − T` with the measured system block, the reply reserve and the
    /// turn's own tokens `T` (the probe's question). Two terms of the plan's worked example are zero here and say why: `tools`
    /// (the probe prompt offers no tools; the real tool block is measured with the real prompt in C02/C04) and `mem` (no notes exist
    /// before C04; the notes of covered exchanges are counted in `B` through `note`).
    nonisolated static func trigger(n: Int, system: Int, reply: Int, turn: Int, exchange e: Int, tokensPerSecond v: Double) -> BuildTrigger.Result? {
        BuildTrigger.due(window: n - system - reply - turn, system: system, fixed: 0, exchange: e, note: max(1, e / planExampleNoteDivisor),
                         readPerBreak: v * planExampleBreakSeconds)
    }

    /// `ctx_matrix{part:"probe", file, nCtx?: 4096, audio?}`: the mechanism proof at the small override size, then the baselines at the
    /// loaded (automatic) size, on ONE load of the weights with the app's LLM parked. The model must be loaded in the app first
    /// (`select_model`), at its automatic size.
    static func probe(_ pipeline: VoicePipeline, _ args: [String: Any]) async throws -> Any {
        try requireIsolatedMic(pipeline)
        let m = try resolveModel(args)
        let llm = pipeline.llmManager.local
        let doMechanism = (args["mechanism"] as? Bool) ?? true, doEngine = (args["engine"] as? Bool) ?? true
        let doSingle = (args["single"] as? Bool) ?? true, doUnified = (args["unified"] as? Bool) ?? true, doCtxB = (args["ctxb"] as? Bool) ?? true
        let stateURL = (args["stateFile"] as? String).map { HarnessCommandsDownload.documents.appendingPathComponent($0) }
        let expectDepth = (args["expectDepth"] as? Int) ?? 0, expectBuild = (args["expectBuild"] as? Int) ?? 0
        // The engine part needs the model loaded in the app at its automatic size (the loaded size is what is measured); the app's
        // loaded file is `loadedModelID` (`ModelRegistry.llmModelPath` is always the default model's file).
        let loadedFile = pipeline.llmManager.loadedModelID.map { ($0 as NSString).lastPathComponent }
        if doEngine, !(llm.isModelLoaded && loadedFile == m.file) {
            throw HarnessError("ctx_matrix probe: select \(m.file) in the app first (select_model); the app has \(loadedFile ?? "no model") loaded")
        }
        let loaded = llm.loadReport
        let live = llm.context
        let nCtx = loaded?.nCtx ?? 0
        let small = (args["nCtx"] as? Int) ?? 4096
        let gen = (args["reply"] as? Int) ?? 32
        let audio = args["audio"] as? String
        let meta = try GGUFInfoStore.shared.metadata(path: m.path)
        var base = llm.contextParams
        base.nCtx = nCtx
        let mechBase = SettingsStore.shared.ctxByModelID[m.file] ?? ContextInitParams()
        let sysTokens = live?.tokenCountNow(llm.persona + llm.protectedSuffix) ?? 0
        let reply = llm.maxTokens
        // The checkpoints the app holds at this depth are already inside the headroom (the fit check counts them as resident).
        let allowance = UInt64(await live?.checkpointBytes ?? 0)
        // The recogniser runs and its final transcripts are dropped: no turn starts, nothing reaches the history or the timeline.
        pipeline.debugDropFinals = true
        defer { pipeline.debugDropFinals = false }
        // The target is not loaded again afterwards: the next step of the script selects what it needs.
        return try await HarnessCommandsSampling.withActiveModelParked(pipeline: pipeline, reload: false) {
            let pm = try ProbeModel(path: m.path)
            var out: [String: Any] = [:]
            if doMechanism { out["mechanism"] = try await mechanismBody(pm, meta: meta, m: m, nCtx: small, gen: 24, base: mechBase) }
            if doEngine {
                out["engine"] = try await engineBody(pipeline, pm: pm, meta: meta, path: m.path, nCtx: nCtx, small: small, gen: gen, audio: audio, base: base, sysTokens: sysTokens, reply: reply, allowance: allowance, single: doSingle, ctxb: doCtxB, unified: doUnified, stateFile: stateURL, expectDepth: expectDepth, expectBuild: expectBuild)
            }
            return out
        }
    }

    static func engineBody(_ pipeline: VoicePipeline, pm: ProbeModel, meta: GGUFMetadata, path: String, nCtx: Int, small: Int, gen: Int, audio: String?,
                           base: ContextInitParams, sysTokens: Int, reply: Int, allowance: UInt64, single: Bool = true, ctxb: Bool = true, unified: Bool = true, stateFile: URL? = nil, expectDepth: Int = 0, expectBuild: Int = 0) async throws -> [String: Any] {
        do {
            let sel = await GGUFTemplateRenderer.select(meta: meta) { pm.tokenize($0).count }
            var seg = try segments(pm: pm, template: sel.template, nCtx: small)
            seg.base = base
            let peak = HarnessCommandsSampling.FootprintPeak()
            let sampler = Task.detached { while !Task.isCancelled { peak.note(MemoryBudget.footprint()); try? await Task.sleep(for: .milliseconds(50)) } }
            defer { sampler.cancel() }
            let box = UncheckedBox((pm, seg))
            let fp0 = MemoryBudget.footprint()
            var out: [String: Any] = ["model": (path as NSString).lastPathComponent, "arch": meta.arch, "nCtx": nCtx, "smallCtx": small,
                                      "build": HarnessCommandsSampling.buildConfig, "recurrent": pm.isRecurrent, "contextParams": base.json, "systemTokens": sysTokens, "replyReserve": reply,
                                      "footprintParkedMB": MemoryBudget.mb(fp0), "weightsMB": MemoryBudget.mb(pm.weightsBytes)]
            for g in [sttRequest, sttStarted, sttEnded] { g.clear() }
            var saved = UncheckedBox<[UInt8]?>(nil)
            // The state is staged through a file only when the part that uses it is another invocation (single without the unified part).
            let stagedOut: URL? = (single && !unified) ? stateFile : nil
            if single {
                // Copy and restore time of the four checkpoint kinds at the small size, where the buffers surely fit.
                let phaseA = try await Task.detached(priority: .userInitiated) { () -> UncheckedBox<[String: Any]> in
                    let (pm, seg) = box.value
                    return UncheckedBox(try runCheckpoints(pm, seg: seg, nCtx: small, system: sysTokens, reply: reply))
                }.value
                out["checkpointsSmall"] = phaseA.value
                // The full automatic size: reading speed with the window full, footprint at the trigger, the four checkpoint kinds.
                let phaseB = try await Task.detached(priority: .userInitiated) { () -> UncheckedBox<([String: Any], [UInt8]?)> in
                    let (pm, seg) = box.value
                    return UncheckedBox(try runFullSingle(pm, seg: seg, nCtx: nCtx, system: sysTokens, reply: reply, gen: gen, allowance: allowance, withCtxB: ctxb, stateFile: stagedOut, modelFile: (path as NSString).lastPathComponent))
                }.value
                out.merge(phaseB.value.0) { $1 }
                saved = UncheckedBox(phaseB.value.1)
            }
            if ctxb && !single {
                guard let stateFile, expectDepth > 0, expectBuild > 0 else { throw HarnessError("the second-context part needs the staged state and the single part's depth and build") }
                let r = try await Task.detached(priority: .userInitiated) { () -> UncheckedBox<[String: Any]> in
                    let (pm, seg) = box.value
                    return UncheckedBox(try runCtxBOnly(pm, seg: seg, nCtx: nCtx, depth: expectDepth, build: expectBuild, gen: gen, stateFile: stateFile, modelFile: (path as NSString).lastPathComponent))
                }.value
                out.merge(r.value) { $1 }
            }
            guard unified else { out["availableMB"] = MemoryBudget.mb(MemoryBudget.available()); out["footprintPeakMB"] = MemoryBudget.mb(peak.value); return out }
            // The unified buffer at the same depth, with the stop trials; the STT injection plays beside the second set.
            let plan = (out["trigger"] as? [String: Any]) ?? [:]
            // Alone, the unified part takes the single part's depth and build (from its evidence) instead of deriving its own.
            let depth = (plan["depth"] as? Int) ?? expectDepth, B = (plan["buildTokens"] as? Int) ?? expectBuild
            let stagedIn: URL? = single ? nil : stateFile
            let injection = Task { @MainActor () -> [String: Any] in
                while !sttRequest.isSet, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
                guard let audio, !Task.isCancelled else { return ["status": "not run"] }
                do {
                    var r = try await HarnessCommands.injectAudio(pipeline: pipeline, rel: audio, onStart: { sttStarted.set() })
                    r["error"] = NSNull()
                    sttEnded.set()
                    return r
                } catch {
                    sttStarted.set(); sttEnded.set()
                    return ["error": "\(error)"]
                }
            }
            defer { injection.cancel() }
            let phaseC = try await Task.detached(priority: .userInitiated) { () -> UncheckedBox<[String: Any]> in
                let (pm, seg) = box.value
                return UncheckedBox(try runFullUnified(pm, seg: seg, nCtx: nCtx, depth: depth, build: B, gen: gen, withSTT: audio != nil, saved: saved.value, system: sysTokens, reply: reply, stateFile: stagedIn, modelFile: (path as NSString).lastPathComponent))
            }.value
            sttRequest.set()
            var inj = await injection.value
            let trials = (phaseC.value["stopWithSTT"] as? [String: Any])?["windows"] as? [[Double]] ?? []
            let t0 = inj["startedAt"] as? Double ?? .infinity, t1 = inj["speechEndAt"] as? Double ?? 0
            inj["trialsInside"] = trials.filter { $0.count == 2 && $0[0] >= t0 && $0[1] <= t1 }.count
            inj["trialsTotal"] = trials.count
            inj["droppedFinals"] = pipeline.debugDroppedFinals
            var c = phaseC.value
            if var w = c["stopWithSTT"] as? [String: Any] { w["windows"] = nil; c["stopWithSTT"] = w }
            out.merge(c) { $1 }
            out["sttInjection"] = inj
            out["footprintPeakMB"] = MemoryBudget.mb(peak.value)
            out["footprintPeakOverParkedMB"] = MemoryBudget.mb(peak.value > fp0 ? peak.value - fp0 : 0)
            out["availableMB"] = MemoryBudget.mb(MemoryBudget.available())
            return out
        }
    }

    /// The four checkpoint kinds at the trigger depth of a small context: size, copy and restore time (buffers fit beside it).
    nonisolated static func runCheckpoints(_ pm: ProbeModel, seg: Segments, nCtx: Int, system: Int, reply: Int) throws -> [String: Any] {
        let c = try pm.makeContext(contextParams(nCtx: nCtx, base: seg.base))
        let units = fillExchanges(pm, count: 64)
        let e = units.reduce(0) { $0 + $1.count } / units.count
        var fill: [Int32] = []
        for u in units { fill += u }
        let warm = try c.read(Array(fill.prefix(e * 4)), seq: 0, from: 0)
        let plan = trigger(n: nCtx, system: system, reply: reply, turn: seg.query.count, exchange: e, tokensPerSecond: warm.tokensPerSecond)
        let F = min(plan?.depth ?? (nCtx - system - reply - e), fill.count)
        c.clear()
        let u = max(1, e / 2)                                  // a user turn is half an exchange
        let marks: [(String, Int)] = [("system", min(system, F)), ("rolling", F - 2 * u), ("turn", F - u), ("beforeLastFrame", F)]
        var pos = 0
        var rows: [[String: Any]] = []
        for (kind, depth) in marks {
            if depth > pos { _ = try c.read(Array(fill[pos..<depth]), seq: 0, from: pos); pos = depth }
            guard let snap = c.stateGet(0) else { rows.append(["kind": kind, "tokens": pos, "error": "get refused"]); continue }
            var row: [String: Any] = ["kind": kind, "tokens": pos, "mb": rounded(Double(snap.data.count) / 1_048_576), "getMs": rounded(snap.ms)]
            if let setMs = c.stateSet(snap.data, into: 0) { row["restoreMs"] = rounded(setMs) } else { row["error"] = "set refused" }
            rows.append(row)
        }
        return ["nCtx": c.nCtx, "exchangeTokens": e, "trigger": plan.map { ["depth": $0.depth, "buildTokens": $0.buildTokens, "k": $0.k] as [String: Any] } ?? NSNull(),
                "readTokensPerSecond": rounded(warm.tokensPerSecond), "kinds": rows]
    }

    /// The single-sequence context at the automatic size, filled to the trigger of 4.4: reading speed by depth, footprint, the sizes
    /// of the four checkpoint kinds (sizes only, no buffer), a turn at the full window, a second context building beside it.
    nonisolated static func runFullSingle(_ pm: ProbeModel, seg: Segments, nCtx: Int, system: Int, reply: Int, gen: Int, allowance: UInt64, withCtxB: Bool = true, stateFile: URL? = nil, modelFile: String = "") throws -> ([String: Any], [UInt8]?) {
        var o: [String: Any] = [:]
        var kept: [UInt8]?
        let fp0 = MemoryBudget.footprint()
        let c = try pm.makeContext(contextParams(nCtx: nCtx, base: seg.base))
        o["single"] = ["createdMB": c.createdMB, "nCtx": c.nCtx, "chunk": c.chunk, "footprintAfterCreateMB": MemoryBudget.mb(MemoryBudget.footprint())]
        let probeUnits = fillExchanges(pm, count: 16)
        let e = probeUnits.reduce(0) { $0 + $1.count } / probeUnits.count
        var fill: [Int32] = probeUnits.flatMap { $0 }
        let warm = try c.read(fill, seq: 0, from: 0)          // the first reading speed: the `v` of the trigger
        guard let plan = trigger(n: nCtx, system: system, reply: reply, turn: seg.query.count, exchange: e, tokensPerSecond: warm.tokensPerSecond) else {
            return (["error": "no trigger depth: the window fills before a step falls due"], nil)
        }
        var next = probeUnits.count
        while fill.count < plan.depth {
            let batch = fillExchanges(pm, count: max(1, (plan.depth - fill.count) / e + 1), startingAt: next)
            next += batch.count
            for u in batch { fill += u }
        }
        fill = Array(fill.prefix(plan.depth))
        let u = max(1, e / 2)
        let marks: [(String, Int)] = [("system", min(system, plan.depth)), ("rolling", plan.depth - 2 * u), ("turn", plan.depth - u), ("beforeLastFrame", plan.depth)]
        var pos = warm.done
        var bands: [[String: Any]] = [["from": 0, "to": pos, "tokens": warm.done, "ms": rounded(warm.ms), "tokensPerSecond": rounded(warm.tokensPerSecond), "maxChunkMs": rounded(warm.maxChunkMs)]]
        var kinds: [[String: Any]] = []
        // What the app leaves unused is main's headroom, of which the checkpoints the app itself holds are already part (the fit check
        // counts them as resident): the system and the rolling checkpoint of this depth, or what the app holds now if that is more.
        // A buffer may use the headroom less that allowance.
        var held = allowance
        var seen: UInt64 = 0
        let tFill = DispatchTime.now().uptimeNanoseconds
        for (kind, depth) in marks {
            if depth > pos {
                let rd = try c.read(Array(fill[pos..<depth]), seq: 0, from: pos)
                bands.append(["from": pos, "to": depth, "tokens": rd.done, "ms": rounded(rd.ms), "tokensPerSecond": rounded(rd.tokensPerSecond), "maxChunkMs": rounded(rd.maxChunkMs)])
                pos = depth
            }
            // Size, and copy and restore time whenever the buffer fits in what is available beside the margin; else the refusal with numbers.
            let size = UInt64(c.stateSize(0))
            if kind == "system" || kind == "rolling" { seen += size; held = max(held, seen) }
            let margin = ContextSizing.headroomBytes > held ? ContextSizing.headroomBytes - held : 0
            let available = MemoryBudget.available()
            var row: [String: Any] = ["kind": kind, "tokens": pos, "mb": MemoryBudget.mb(size), "availableMB": MemoryBudget.mb(available), "marginMB": MemoryBudget.mb(margin), "headroomMB": MemoryBudget.mb(ContextSizing.headroomBytes), "allowanceMB": MemoryBudget.mb(held)]
            if size + margin <= available, let snap = c.stateGet(0) {
                row["fits"] = true
                row["getMs"] = rounded(snap.ms)
                if let setMs = c.stateSet(snap.data, into: 0) { row["restoreMs"] = rounded(setMs) } else { row["error"] = "set refused" }
                if kind == "beforeLastFrame" { kept = snap.data }
            } else {
                row["fits"] = false
                row["refused"] = "state \(MemoryBudget.mb(size)) MB + margin \(MemoryBudget.mb(margin)) MB exceeds the \(MemoryBudget.mb(available)) MB available"
            }
            kinds.append(row)
        }
        o["trigger"] = ["depth": plan.depth, "buildTokens": plan.buildTokens, "k": plan.k, "coveredExchanges": plan.coveredExchanges, "exchangeTokens": e,
                        "readTokensPerSecondUsed": rounded(warm.tokensPerSecond), "noteTokensPerExchange": max(1, e / planExampleNoteDivisor),
                        "breakSeconds": planExampleBreakSeconds, "window": nCtx - system - reply - seg.query.count, "turnTokens": seg.query.count, "toolsTokens": 0, "memTokens": 0]
        o["fill"] = ["tokens": plan.depth, "ms": rounded(ms(tFill)), "bands": bands]
        // Reading speed with the window full: tokens over time across the bands that are at least one chunk (a decode is timed to the end
        // of its GPU work); the band speeds are kept so the spread can be checked.
        let big = bands.filter { ($0["tokens"] as? Int ?? 0) >= c.chunk }
        let bigTokens = big.reduce(0) { $0 + ($1["tokens"] as? Int ?? 0) }, bigMs = big.reduce(0.0) { $0 + ($1["ms"] as? Double ?? 0) }
        o["readTokensPerSecondFull"] = bigMs > 0 ? rounded(Double(bigTokens) / (bigMs / 1000)) : 0
        o["readBandsUsed"] = big.count
        o["checkpointsAtFull"] = kinds
        o["footprintFullSingleMB"] = MemoryBudget.mb(MemoryBudget.footprint())
        o["footprintFullSingleOverParkedMB"] = MemoryBudget.mb(MemoryBudget.footprint() > fp0 ? MemoryBudget.footprint() - fp0 : 0)
        let rq = try c.read(seg.query, seq: 0, from: pos)
        let g = try c.generate(seq: 0, from: pos + seg.query.count, maxTokens: gen, stopAtEOG: false)
        o["turnAtFullWindow"] = ["tokensRead": seg.query.count, "readMs": rounded(rq.ms), "firstTokenMs": rounded(rq.ms + g.firstTokenMs),
                                 "replyTokens": g.tokens.count, "replyTokensAsked": gen, "replyTokensPerSecond": rounded(g.decodeTokensPerSecond)]
        // The full-depth state is staged through the app container when the unified or second-context part runs as another invocation: written
        // here, read back there; the copy cost is its own cell.
        if let stateFile {
            guard let buf = kept else { throw HarnessError("the full-depth state did not fit beside the context (see checkpointsAtFull): it cannot be staged") }
            try FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let t0 = DispatchTime.now().uptimeNanoseconds
            try? FileManager.default.removeItem(at: identityURL(stateFile))
            try Data(buf).write(to: stateFile, options: .atomic)
            try JSONSerialization.data(withJSONObject: ["modelFile": modelFile, "nCtx": nCtx, "depth": plan.depth, "build": plan.buildTokens, "bytes": buf.count] as [String: Any]).write(to: identityURL(stateFile), options: .atomic)
            o["stagedState"] = ["mb": MemoryBudget.mb(UInt64(buf.count)), "writeMs": rounded(ms(t0)), "depth": plan.depth, "buildTokens": plan.buildTokens, "file": stateFile.lastPathComponent]
            kept = nil
        }
        if withCtxB {
        // Mechanism 3 at full size: a second context sized to the build, building beside the full sequence 0.
        let nB = ((plan.buildTokens + seg.query.count + gen + c.chunk + 255) / 256) * 256
        let fpBefore = MemoryBudget.footprint()
        let cb = try pm.makeContext(contextParams(nCtx: nB, base: seg.base))
        let build = Array(fill.prefix(plan.buildTokens))
        let rb = try cb.read(build, seq: 0, from: 0)
        let fpWith = MemoryBudget.footprint()
        o["secondContextAtFull"] = ["nCtx": cb.nCtx, "createdMB": cb.createdMB, "buildTokens": build.count, "buildMs": rounded(rb.ms),
                                    "readTokensPerSecond": rounded(rb.tokensPerSecond), "footprintMB": MemoryBudget.mb(fpWith),
                                    "growthOverFullSingleMB": MemoryBudget.mb(fpWith > fpBefore ? fpWith - fpBefore : 0)]
        }
        return (o, kept)
    }

    /// `c01-state.json` beside the staged state: what the state was written for.
    nonisolated static func identityURL(_ stateFile: URL) -> URL { stateFile.deletingLastPathComponent().appendingPathComponent("c01-state.json") }

    /// A reader of the staged state asserts all five facts of its identity before the state is restored, and throws otherwise.
    nonisolated static func verifyStagedState(_ stateFile: URL, modelFile: String, nCtx: Int, depth: Int, build: Int, bytes: Int) throws {
        guard let raw = try? Data(contentsOf: identityURL(stateFile)), let id = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
            throw HarnessError("the staged state has no identity file (c01-state.json): it was not written by the single part")
        }
        var wrong: [String] = []
        if (id["modelFile"] as? String) != modelFile { wrong.append("model \(id["modelFile"] ?? "?") != \(modelFile)") }
        if (id["nCtx"] as? Int) != nCtx { wrong.append("n_ctx \(id["nCtx"] ?? "?") != \(nCtx)") }
        if (id["depth"] as? Int) != depth { wrong.append("depth \(id["depth"] ?? "?") != \(depth)") }
        if (id["build"] as? Int) != build { wrong.append("build \(id["build"] ?? "?") != \(build)") }
        if (id["bytes"] as? Int) != bytes { wrong.append("bytes \(id["bytes"] ?? "?") != \(bytes)") }
        guard wrong.isEmpty else { throw HarnessError("the staged state is not this run's: " + wrong.joined(separator: "; ")) }
    }

    /// The staged state restored into a single context at the automatic size, and a second context building beside it: the footprint with
    /// a second context at the full window, in an invocation of its own. `depth` and `build` are the single part's (checked against the state).
    nonisolated static func runCtxBOnly(_ pm: ProbeModel, seg: Segments, nCtx: Int, depth: Int, build B: Int, gen: Int, stateFile: URL, modelFile: String) throws -> [String: Any] {
        var o: [String: Any] = [:]
        let fp0 = MemoryBudget.footprint()
        let c = try pm.makeContext(contextParams(nCtx: nCtx, base: seg.base))
        let t0 = DispatchTime.now().uptimeNanoseconds
        let data = try Data(contentsOf: stateFile, options: .mappedIfSafe)
        let readMs = ms(t0)
        try verifyStagedState(stateFile, modelFile: modelFile, nCtx: nCtx, depth: depth, build: B, bytes: data.count)
        guard let setMs = c.stateSet([UInt8](data), into: 0), c.seqPosMax(0) == depth - 1 else {
            throw HarnessError("the staged state did not restore to depth \(depth) (position max \(c.seqPosMax(0)))")
        }
        o["stateCopy"] = ["readMs": rounded(readMs), "restoreMs": rounded(setMs), "mb": MemoryBudget.mb(UInt64(data.count)), "depth": depth]
        let fill = Array(fillExchanges(pm, count: B / 150 + 8).flatMap { $0 }.prefix(B))
        let nB = ((B + seg.query.count + gen + c.chunk + 255) / 256) * 256
        let fpBefore = MemoryBudget.footprint()
        let cb = try pm.makeContext(contextParams(nCtx: nB, base: seg.base))
        let rb = try cb.read(fill, seq: 0, from: 0)
        let fpWith = MemoryBudget.footprint()
        o["footprintFullSingleMB"] = MemoryBudget.mb(fpBefore)
        o["footprintFullSingleOverParkedMB"] = MemoryBudget.mb(fpBefore > fp0 ? fpBefore - fp0 : 0)
        o["secondContextAtFull"] = ["nCtx": cb.nCtx, "createdMB": cb.createdMB, "buildTokens": fill.count, "buildMs": rounded(rb.ms),
                                    "readTokensPerSecond": rounded(rb.tokensPerSecond), "footprintMB": MemoryBudget.mb(fpWith),
                                    "growthOverFullSingleMB": MemoryBudget.mb(fpWith > fpBefore ? fpWith - fpBefore : 0)]
        return o
    }

    /// The unified two-sequence context at the same depth: sequence 0 filled by reading, a build of the trigger's size on sequence 1,
    /// footprint, reply speed, and the stop latency of one prefill chunk alone and with the STT injection running.
    nonisolated static func runFullUnified(_ pm: ProbeModel, seg: Segments, nCtx: Int, depth depthIn: Int, build BIn: Int, gen: Int, withSTT: Bool, saved: [UInt8]?, system: Int, reply: Int, stateFile: URL? = nil, modelFile: String = "") throws -> [String: Any] {
        var o: [String: Any] = [:]
        var depth = depthIn, B = BIn
        let fp0 = MemoryBudget.footprint()
        let uni = try pm.makeContext(contextParams(nCtx: nCtx, base: seg.base, seqs: 2, unified: true, swaFull: pm.swaWindow > 0 ? true : nil))
        var fill: [Int32] = []
        var i = 0
        var already = 0
        if depth == 0 {
            // No single-sequence phase ran in this invocation: the trigger is derived here, from the speed of the first reads on sequence 0.
            let first = fillExchanges(pm, count: 16)
            let e = first.reduce(0) { $0 + $1.count } / first.count
            fill = first.flatMap { $0 }; i = 16
            let warm = try uni.read(fill, seq: 0, from: 0)
            already = fill.count
            guard let plan = trigger(n: nCtx, system: system, reply: reply, turn: seg.query.count, exchange: e, tokensPerSecond: warm.tokensPerSecond) else {
                return ["error": "no trigger depth: the window fills before a step falls due"]
            }
            depth = plan.depth; B = plan.buildTokens
            o["trigger"] = ["depth": plan.depth, "buildTokens": plan.buildTokens, "k": plan.k, "exchangeTokens": e, "readTokensPerSecondUsed": rounded(warm.tokensPerSecond)]
        }
        while fill.count < depth { for u in fillExchanges(pm, count: 16, startingAt: i) { fill += u }; i += 16 }
        fill = Array(fill.prefix(depth))
        // Sequence 0 comes from the single context's state where that buffer was kept; else it is read again.
        var restored = false
        var source = saved
        if let stateFile, depthIn > 0 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let data = try Data(contentsOf: stateFile, options: .mappedIfSafe)
            o["stateCopyRead"] = ["readMs": rounded(ms(t0)), "mb": MemoryBudget.mb(UInt64(data.count))]
            try verifyStagedState(stateFile, modelFile: modelFile, nCtx: nCtx, depth: depthIn, build: BIn, bytes: data.count)
            source = [UInt8](data)
        }
        if let source, let setMs = uni.stateSet(source, into: 0) {
            guard uni.seqPosMax(0) == depth - 1 else { throw HarnessError("the staged state restored to position \(uni.seqPosMax(0)), not the single part's depth \(depth)") }
            restored = true; o["restoreIntoUnifiedMs"] = rounded(setMs)
        } else if stateFile != nil { throw HarnessError("the staged state could not be restored into the unified context") }
        if !restored { if already == 0 { uni.clearSeq(0) }; _ = try uni.read(Array(fill[already...]), seq: 0, from: already) }
        o["unifiedFilledFrom"] = restored ? "single context state" : "read again"
        let fpFull = MemoryBudget.footprint()
        o["unifiedCreatedMB"] = uni.createdMB
        o["footprintFullUnifiedMB"] = MemoryBudget.mb(fpFull)
        let build = Array(fill.prefix(B))
        let rb = try uni.read(build, seq: 1, from: 0)
        let fpBuild = MemoryBudget.footprint()
        o["buildOnUnified"] = ["tokens": B, "ms": rounded(rb.ms), "tokensPerSecond": rounded(rb.tokensPerSecond), "maxChunkMs": rounded(rb.maxChunkMs),
                               "footprintMB": MemoryBudget.mb(fpBuild), "growthOverFullUnifiedMB": MemoryBudget.mb(fpBuild > fpFull ? fpBuild - fpFull : 0),
                               "sidePositionMax": uni.seqPosMax(1), "mainPositionMax": uni.seqPosMax(0), "growthOverParkedMB": MemoryBudget.mb(fpBuild > fp0 ? fpBuild - fp0 : 0)]
        let rq = try uni.read(seg.query, seq: 0, from: depth)
        let g = try uni.generate(seq: 0, from: depth + seg.query.count, maxTokens: gen, stopAtEOG: false)
        o["turnAtFullWindowUnified"] = ["tokensRead": seg.query.count, "readMs": rounded(rq.ms), "firstTokenMs": rounded(rq.ms + g.firstTokenMs),
                                        "replyTokens": g.tokens.count, "replyTokensAsked": gen, "replyTokensPerSecond": rounded(g.decodeTokensPerSecond)]
        // Stop latency: the flag is set partway through a chunk of the side build; the read returns at the chunk boundary.
        let stop = ProbeStop()
        let probe = Array(build.prefix(max(uni.chunk * 6, uni.chunk)))
        let chunkMs = max(1, rb.maxChunkMs)
        func trial(_ i: Int) throws -> (latency: Double?, window: [Double]) {
            uni.clearSeq(1)
            stop.clear()
            let delay = chunkMs * (0.35 + 0.6 * Double(i % 3)) / 1000
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { stop.set() }
            let start = CFAbsoluteTimeGetCurrent()
            let r = try uni.read(probe, seq: 1, from: 0, stop: stop)
            let back = DispatchTime.now().uptimeNanoseconds
            let end = CFAbsoluteTimeGetCurrent()
            return (r.stopped && stop.setTime > 0 ? Double(back &- stop.setTime) / 1e6 : nil, [start, end])
        }
        var alone: [Double] = []
        for i in 0..<4 { if let l = try trial(i).latency { alone.append(l) } }
        o["stopAlone"] = ProbeStats.summary(alone).merging(["chunkTokens": uni.chunk, "chunkMs": rounded(rb.maxChunkMs)]) { $1 }
        if withSTT {
            sttRequest.set()
            let deadline = Date().addingTimeInterval(10)
            while !sttStarted.isSet, Date() < deadline { Thread.sleep(forTimeInterval: 0.002) }
            var lat: [Double] = []
            var windows: [[Double]] = []
            var i = 0
            while !sttEnded.isSet, sttStarted.isSet, i < 24 {
                let t = try trial(i)
                if let l = t.latency { lat.append(l) }
                windows.append(t.window)
                i += 1
            }
            o["stopWithSTT"] = ProbeStats.summary(lat).merging(["chunkTokens": uni.chunk, "windows": windows]) { $1 }
        } else {
            o["stopWithSTT"] = ["status": "no audio given"]
        }
        return o
    }

    // MARK: - turns (the app's own turns at the loaded size)

    /// `ctx_matrix{part:"turns", audios, timeout?, phase?: "all" | "a" | "b", expectTokens?, expectNCtx?, expectModel?, aPrefillMs?}`.
    /// `phase` splits a window read that does not fit one invocation: `a` reads the first half of the history through the app's own
    /// pre-decode (the real path) and leaves the context loaded with its rolling checkpoint; `b` first checks the loaded model, the size
    /// and the exact token count `a` left, then runs the measured turns, the first of which reads the other half.
    static func turns(_ pipeline: VoicePipeline, _ args: [String: Any]) async throws -> Any {
        try requireIsolatedMic(pipeline)
        let llm = pipeline.llmManager.local
        guard llm.isModelLoaded, let ctx = llm.context, let loaded = llm.loadReport else { throw HarnessError("ctx_matrix turns: model not loaded") }
        let phase = (args["phase"] as? String) ?? "all"
        let stallS = (args["timeout"] as? Double) ?? 60
        guard let all = args["audios"] as? [String], all.count >= 3 else {
            throw HarnessError("ctx_matrix turns: audios needs a warm-up, the turn that reads the window and the turns that reuse it")
        }
        // The first recording is a warm-up turn at an empty history: the speech model loads on first use, and loading it beside a full
        // window and its checkpoints draws a memory warning that drops them. A phone in use has spoken before; the measured turns are the rest.
        // (Phase `b` follows phase `a` on the same running app: no warm-up.)
        let warmup = phase == "b" ? nil : all[0]
        let audios = Array(all.dropFirst())   // the first recording is the warm-up's (unused in phase b)
        let n = loaded.nCtx
        var o: [String: Any] = ["nCtx": n, "model": pipeline.llmManager.loadedModelID ?? "", "arch": llm.ggufMeta?.arch ?? "", "build": HarnessCommandsSampling.buildConfig,
                                 "recurrent": ctx.isRecurrent, "phase": phase, "camera": SettingsStore.shared.camera.mode.rawValue,
                                 "projectorLoadedAtStart": llm.isVisionLoaded]
        pipeline.debugDropFinals = false
        defer { pipeline.resetChat() }
        // Fill the history to what the prompt fitter holds: its budget is `n − the reply reserve`, and the prompt carries the system block
        // (persona and the instruction as sent with the tools), the tool section it reserves (the tools' JSON + 160) and the template's own
        // markup. All of it is measured here with the loaded tokenizer and template, then one exchange is left for each measured turn: a
        // seed that the fitter has to cut shifts the prefix on every turn and every turn re-reads the window.
        func tokens(_ s: String) -> Int { ctx.tokenCountNow(s) }
        let tools = pipeline.toolRegistry.enabledSpecs()
        let sys = llm.persona + PromptComposer.suffix(llm.protectedSuffix, tools: tools)
        let toolTokens = tools.isEmpty ? 0 : tokens(ToolFormats.toolsJSON(tools).joined(separator: "\n")) + 160
        func exchangeTexts(_ i: Int) -> (String, String) {
            (ProbeText.passage("history user \(i)", tokens: exchangeSentenceTokens, count: tokens), ProbeText.passage("history reply \(i)", tokens: exchangeSentenceTokens, count: tokens))
        }
        func renderedTokens(_ k: Int) -> Int {
            var m: [ChatMessage] = [ChatMessage(role: .system, content: sys)]
            for i in 0..<k { let (u, a) = exchangeTexts(i); m.append(ChatMessage(role: .user, content: u)); m.append(ChatMessage(role: .assistant, content: a)) }
            m.append(ChatMessage(role: .user, content: "tell me one small thing about the number three in one short sentence"))
            return tokens(llm.template.render(m, addGenerationPrompt: true, thinking: llm.thinking, continueFinalAssistant: false))
        }
        let base = renderedTokens(0)
        let perExchange = max(1, (renderedTokens(8) - base) / 8)
        let room = n - llm.maxTokens - toolTokens - base - perExchange * (audios.count + 1)
        let i = max(0, room / perExchange)
        var msgs: [(ConversationMessage.Role, String)] = []
        var total = 0
        for k in 0..<i { let (u, a) = exchangeTexts(k); msgs.append((.user, u)); msgs.append((.assistant, a)); total += tokens(u) + tokens(a) }
        o["seededExchanges"] = i
        o["seededTokens"] = total
        o["seedPlan"] = ["systemAndQuestionTokens": base, "tokensPerExchange": perExchange, "toolTokens": toolTokens, "room": room]
        if let warmup {
            pipeline.resetChat()
            let warm = try await spokenTurn(pipeline, warmup, stallS: stallS)
            o["warmup"] = ["firstAudioMs": warm["firstAudioMs"] ?? 0, "heard": warm["heard"] ?? ""]
        }
        let warnings0 = llm.memoryWarnings

        if phase == "a" {
            // The first half of the history, read through the app's own pre-decode: the context is left loaded, with its rolling checkpoint
            // right before the user's words.
            let half = i / 2
            pipeline.debugSeedHistory(Array(msgs.prefix(2 * half)))
            await ctx.invalidateKV(); await ctx.discardCheckpoints()
            let empty = ConversationMessage(role: .user, text: "")
            guard llm.preDecode(messages: (pipeline.conversationHistory + [empty]).chatMessages, params: llm.sampling) else { throw HarnessError("phase a: the pre-decode did not start") }
            await llm.finishWarm()
            let st = llm.lastPrefix
            let left = await ctx.rollingCheckpoint?.tokens ?? 0
            guard left > 0 else { throw HarnessError("phase a: the pre-decode left no rolling checkpoint (memory warnings \(llm.memoryWarnings - warnings0))") }
            o["a"] = ["exchanges": half, "promptTokens": st?.tokens ?? 0, "prefillMs": r1(st?.ms ?? 0), "rollingTokens": left, "mode": st?.mode.rawValue ?? ""]
            o["leftTokens"] = left
            o["memoryWarningsDuringTurns"] = llm.memoryWarnings - warnings0
            o["footprintMB"] = MemoryBudget.mb(MemoryBudget.footprint()); o["availableMB"] = MemoryBudget.mb(MemoryBudget.available())
            return o
        }
        if phase == "b" {
            // What `a` left must be what is here: the same model, the same size and exactly the token count `a` reported.
            let left = await ctx.rollingCheckpoint?.tokens ?? 0
            guard let model = args["expectModel"] as? String, (pipeline.llmManager.loadedModelID ?? "").hasSuffix(model) else { throw HarnessError("phase b: the loaded model is not the one phase a loaded") }
            guard let eN = args["expectNCtx"] as? Int, eN == n else { throw HarnessError("phase b: n_ctx \(n) is not phase a's \(args["expectNCtx"] ?? "?")") }
            guard let eT = args["expectTokens"] as? Int, eT == left else { throw HarnessError("phase b: the rolling checkpoint holds \(left) tokens, phase a left \(args["expectTokens"] ?? "?")") }
            o["verifiedFromA"] = ["model": model, "nCtx": n, "rollingTokens": left]
            pipeline.debugSeedHistory(msgs)
        } else {
            pipeline.debugSeedHistory(msgs)
            // The first turn starts with nothing resident (sequence 0 lost: memory emptied, checkpoints gone).
            await ctx.invalidateKV(); await ctx.discardCheckpoints()
        }
        var rows: [String: Any] = [:]
        // On this build a lost sequence 0 is re-read as the whole window, so the first turn is both the "turn that reads the whole window" and
        // the "turn that has lost its state".
        var first = try await spokenTurn(pipeline, audios[0], stallS: stallS)
        if phase == "b", let aMs = args["aPrefillMs"] as? Double {
            first["coldWindowReadMsSum"] = r1(aMs + ((first["prefillMs"] as? Double) ?? 0))
            first["coldWindowReadMsSumOf"] = "phase a's pre-decode prefill + this turn's prefill (a sum of two measured parts, not one read)"
            first["coldFirstAudioMsSum"] = r1(aMs + ((first["firstAudioMs"] as? Double) ?? 0))
            first["coldFirstAudioMsSumOf"] = "phase a's pre-decode prefill + this turn's first audio from the end of the utterance (a sum of two measured parts, not one turn)"
        }
        rows["turnFullRead"] = first
        rows["turnLostState"] = ["sameMeasurementAs": "turnFullRead",
                                 "why": "on this build a lost sequence 0 is re-read as the whole window; the step-form prompt of 4.4 does not exist yet"]
        var reuse: [[String: Any]] = []
        // A hybrid model reuses its state only through the rolling checkpoint. If a memory warning dropped it, the next turn would re-read the
        // whole window (minutes): that is recorded with the numbers, and the turn is not started.
        let rollingNow = await ctx.rollingCheckpoint?.tokens ?? 0
        let checkpointKept = !ctx.isRecurrent || rollingNow > 0
        o["rollingCheckpointKeptAfterFullRead"] = checkpointKept
        if checkpointKept {
            for a in audios.dropFirst() { reuse.append(try await spokenTurn(pipeline, a, stallS: stallS)) }
        } else {
            o["reuseNotRun"] = "the rolling checkpoint was dropped (memory warning) after the turn that read the window: the next turn would re-read the whole window"
        }
        rows["turnReuse"] = reuse
        rows["turnAfterFullRead"] = reuse.first ?? [:]
        rows["turnReuseSummary"] = ["firstTokenMs": ProbeStats.summary(reuse.compactMap { $0["firstTokenMs"] as? Double }),
                                    "firstAudioMs": ProbeStats.summary(reuse.compactMap { $0["firstAudioMs"] as? Double })]
        o["turns"] = rows
        o["memoryWarningsDuringTurns"] = llm.memoryWarnings - warnings0
        o["lastWarning"] = ["footprintMB": llm.lastWarningFootprintMB, "availableMB": llm.lastWarningAvailableMB, "droppedCheckpointMB": llm.lastWarningDroppedMB,
                            "projectorLoaded": llm.lastWarningProjectorLoaded, "shed": llm.lastWarningShed, "detail": llm.lastWarningDetail, "history": llm.warningHistory]
        // The checkpoints the app itself took at this depth: size, copy time when taken, restore time now.
        o["liveCheckpoints"] = await ctx.checkpointCosts()
        o["checkpointMB"] = Double(await ctx.checkpointBytes) / 1_048_576
        o["footprintMB"] = MemoryBudget.mb(MemoryBudget.footprint())
        o["availableMB"] = MemoryBudget.mb(MemoryBudget.available())
        return o
    }

    /// One real turn through the real audio path: a recording is played into the recogniser (mic isolated), and the delays are timed
    /// from the end of the utterance (the last speech frame), the first-word delay of 4.6.
    static func spokenTurn(_ pipeline: VoicePipeline, _ rel: String, stallS: Double = 60) async throws -> [String: Any] {
        let llm = pipeline.llmManager.local
        let a = pipeline.sharedAudio
        let began = Date()
        let before = pipeline.debugTurnsBegun
        let mono0 = VoicePipeline.monotonicMs()   // the turn's latency record counts only when its utterance ended after this
        a.startCapture()
        a.resetPlaybackStats()
        let inj: [String: Any]
        do { inj = try await HarnessCommands.injectAudio(pipeline: pipeline, rel: rel) } catch { _ = a.stopCapture(); throw error }
        let speechEnd = (inj["speechEndAt"] as? Double) ?? CFAbsoluteTimeGetCurrent()
        // The turn that reads the whole window takes minutes; the wait ends when the turn does. `stallS` is a stall allowance, not a total
        // (as `timeline_turn`): the turn fails only when nothing advanced for that long (prefill chunks, generated tokens, the reply growing,
        // the history or the pipeline state changing).
        var seen = (WorkProgress.value, pipeline.currentResponse.count, pipeline.conversationHistory.count, pipeline.debugTurnsBegun, pipeline.state)
        var lastMove = Date()
        while true {
            if pipeline.debugTurnsBegun > before, pipeline.state == .listening || pipeline.state == .idle { break }
            let now = (WorkProgress.value, pipeline.currentResponse.count, pipeline.conversationHistory.count, pipeline.debugTurnsBegun, pipeline.state)
            if now != seen { seen = now; lastMove = Date() }
            if Date().timeIntervalSince(lastMove) > stallS { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let cap = a.stopCapture()
        guard pipeline.debugTurnsBegun > before else { throw HarnessError("the recording \(rel) started no turn (transcript not recognised, nothing advanced for \(Int(stallS)) s)") }
        guard pipeline.state == .listening || pipeline.state == .idle else { throw HarnessError("the turn for \(rel) stalled: nothing advanced for \(Int(stallS)) s, state=\(pipeline.state)") }
        let st = llm.lastPrefix
        let heard = pipeline.conversationHistory.last(where: { $0.role == .user })?.text ?? ""
        // The reply's first audio from the end of the injected speech: the first captured chunk at or after the time the turn's own latency record
        // says the reply's first segment was scheduled (`TurnLatency.firstAudioAt`, VoicePipeline.segmentBegan; monotonic ms, converted with the
        // clock offset read now). The acknowledgement phrase the turn flow speaks at the end of the utterance (conversation-feel plan, L4) is sound in
        // the capture before the model's first token and is reported apart (`backchannelMs`). A turn without a record of its own (its utterance end
        // before `mono0`) or with nothing scheduled reports the capture's first chunk, as before, or -1 when nothing played.
        let offsetMs = CFAbsoluteTimeGetCurrent() * 1000 - VoicePipeline.monotonicMs()
        let lat = pipeline.turnLatencies.last.flatMap { $0.endAt >= mono0 ? $0 : nil }
        let replyChunk = lat?.firstAudioAt.flatMap { at in cap.chunks.first { $0.t * 1000 >= at + offsetMs - 20 } }
        let replyAudioMs: Double = (replyChunk ?? cap.chunks.first).map { r1(($0.t - speechEnd) * 1000) } ?? -1
        return ["firstAudioMs": replyAudioMs, "captureFirstAudioMs": cap.chunks.first.map { r1(($0.t - speechEnd) * 1000) } ?? -1,
                "backchannelMs": lat.flatMap { l in l.backchannelBeganAt.map { r1($0 - l.endAt) } } ?? NSNull(), "backchannel": lat?.backchannel ?? NSNull(),
                "firstTokenMs": r1(llm.lastTTFTms), "wallS": r1(Date().timeIntervalSince(began)),
                "heard": heard, "promptTokens": st?.tokens ?? 0, "mode": st?.mode.rawValue ?? "", "reused": st?.reused ?? 0, "prefillMs": r1(st?.ms ?? 0),
                "readTokensPerSecond": r1((st?.ms ?? 0) > 0 ? Double((st?.tokens ?? 0) - (st?.reused ?? 0)) / ((st?.ms ?? 1) / 1000) : 0),
                "historyKept": llm.lastHistoryKept, "reason": llm.lastReason, "footprintMB": MemoryBudget.mb(MemoryBudget.footprint()),
                "availableMB": MemoryBudget.mb(MemoryBudget.available()), "memoryWarningsSoFar": llm.memoryWarnings, "projectorLoaded": llm.isVisionLoaded, "utteranceEndToSpeechStartMs": r1((speechEnd - ((inj["startedAt"] as? Double) ?? speechEnd)) * 1000)]
    }

    /// `ctx_models`: which catalog files are on the phone.
    static func installedModels() -> [[String: Any]] {
        ModelCatalog.bundled.entries.map { e in
            let r = ModelResolver.resolve(e.hfFilename)
            return ["model": e.model, "quant": e.quant, "file": e.hfFilename, "installed": r.path != nil,
                    "projector": e.mmproj.map { ModelFileStore.shared.locate(file: $0.hfFilename) != nil } ?? NSNull()]
        }
    }
}
#endif
