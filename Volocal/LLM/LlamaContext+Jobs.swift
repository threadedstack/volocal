import Foundation
import LlamaSwift

private let logger = VLog.logger("llm")

// Background work on the llama context (context plan 4.4): a prompt is read ahead of the turn that will use it, in the cells the
// mechanism C01 proved for the model gives it, and the stop flag of the job is its own: stopping a job never sets the turn abort flag
// or `prefixValid`, so sequence 0 stays reusable.
//
// Two lanes read a target prompt chunk by chunk (`jobAdvance`): `.live` is sequence 0 itself (the prewarm reads the last exchange so the
// next turn reads only its new message), `.build` is the place the next prompt is built (`BuildMechanism`): a second sequence of the
// unified buffer, or sequence 0 of a second context on the same weights. Mechanism 1 changes sequence 0 in place (`jobRewriteInPlace`).
// A finished build moves to sequence 0 by the swap way C01 proved (`jobSwap`).

/// The job stop flag (4.4): set from any thread (the idle scheduler's stop, a turn that starts), checked before every prefill chunk.
final class JobStop: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }
    func clear() { lock.lock(); flag = false; lock.unlock() }
}

enum JobLane: String, Sendable { case live, build }

/// A prompt to read ahead: what the next real turn starts with. The boundary is where the next prompt rendered with two different user
/// texts (`renderA`, `renderB`) stops being equal (4.4, prewarm): found on tokens, not on text, so a token that merges with the user's
/// first characters is never read.
struct JobTarget: Sendable {
    var renderA: String
    var renderB: String
    /// The text both renders share before the user's text.
    var prefixText: String
    var addSpecial: Bool
    var images: [VisionImage]
    /// Where the system block ends and where the history ends (text prefixes of `renderA`): the checkpoints models that cannot trim take.
    var hints: PrefixHints
    /// The most entries the live lane may read to reach the target (the prewarm reads the last exchange, never the window: after a lost
    /// sequence the first turn reads it, 4.4 "Bounded read"). nil: no limit (the build lane).
    var readLimit: Int? = nil

    /// Same target, same key: the tokenisation is made once per distinct target.
    var key: Int {
        var h = Hasher()
        h.combine(renderA); h.combine(renderB); h.combine(addSpecial)
        h.combine(hints.systemText); h.combine(hints.historyText)
        for i in images { h.combine(i.id) }
        return h.finalize()
    }
}

struct JobProgress: Sendable {
    /// Entries of the target resident in the lane, and the target's length.
    var done = 0
    var total = 0
    /// The lane holds the whole target.
    var complete = false
    /// The stop flag, a turn in flight or a suspend ended the call; what is resident is kept.
    var stopped = false
    /// The lane has no cells left for the next chunk (the live prompt and the build fill the shared buffer).
    var noRoom = false
    var tokensRead = 0
    var cellsRead = 0
    var chunks = 0
    var ms = 0.0
    var maxChunkMs = 0.0
    /// The lane held more than the target's common prefix and went back to `backedTo` (from `backedFrom`).
    var backedFrom: Int?
    var backedTo: Int?
    var restored: CheckpointKind?
    /// The live lane was asked to read more than the limit of the target: nothing was read.
    var refused = false
}

struct JobSwapReport: Sendable {
    var way: SwapWay
    var ms = 0.0
    var entries = 0
    var positions = 0
}

enum JobError: LocalizedError {
    case noLane, noTarget, swapFailed(String)
    var errorDescription: String? {
        switch self {
        case .noLane: return "job: the context has no place for a build"
        case .noTarget: return "job: the next prompt has no boundary"
        case .swapFailed(let s): return "job: swap failed: \(s)"
        }
    }
}

/// What the build lane holds: the entries read so far and the checkpoints taken while reading (4.4: the system block's and the last
/// exchange boundary's, for models that cannot trim).
struct BuildLane {
    var entries: [KVEntry] = []
    var system: StateCheckpoint?
    var rolling: StateCheckpoint?
}

/// The target as the engine reads it.
final class ResolvedTarget: @unchecked Sendable {
    let key: Int
    let entries: [KVEntry]
    /// Kept alive: the image chunks the entries point into.
    let chunks: PromptChunks?
    /// Entry indices at which a checkpoint is taken while reading (a hint that is a token prefix of the target).
    let marks: [(entry: Int, kind: CheckpointKind)]
    init(key: Int, entries: [KVEntry], chunks: PromptChunks?, marks: [(entry: Int, kind: CheckpointKind)]) {
        self.key = key; self.entries = entries; self.chunks = chunks; self.marks = marks
    }
}

struct JobState {
    var build = BuildLane()
    var mechanism: BuildMechanism?
    var swapWay: SwapWay = .seqCopy
    /// Mechanism 3's second context and its size in cells.
    var second: OpaquePointer?
    var secondCells = 0
    var resolved: ResolvedTarget?
    /// Footprint the second context added when it was created (counted by the fit check).
    var secondMB = 0.0
    /// The note job in progress (4.3, `LlamaContext+Notes.swift`): it reads and writes in the same second place as the build.
    var note: NoteLane?
}

extension LlamaContext {
    // MARK: Configuration

    var jobMechanism: BuildMechanism? { jobs.mechanism }
    var jobHasSecondContext: Bool { jobs.second != nil }

    /// Entries resident in a lane.
    func jobResident(_ lane: JobLane) -> Int { lane == .live ? (prefixValid ? kvEntries.count : 0) : jobs.build.entries.count }

    /// Cells the lane's entries take.
    func jobCells(_ lane: JobLane) -> Int {
        lane == .live ? KVEntries.cells(prefixValid ? kvEntries : []) : KVEntries.cells(jobs.build.entries)
    }

    /// Mechanism 3: creates the second context sized to `cells` (rounded up to the context granularity). Its memory is measured.
    func jobEnsureSecondContext(cells: Int) throws -> Double {
        guard jobs.mechanism == .secondContext else { throw JobError.noLane }
        let want = (max(cells, 1) + ContextSizing.granularity - 1) / ContextSizing.granularity * ContextSizing.granularity
        if jobs.second != nil, jobs.secondCells >= want { return jobs.secondMB }
        freeSecondContext()
        jobs.build = BuildLane()   // what the build held lived in the context just freed
        if let context, let mem = llama_get_memory(context), hasSideSequence { _ = llama_memory_seq_rm(mem, 1, -1, -1) }   // and what a shared-cell build held
        var c = llama_context_default_params()
        let r = loadReport
        c.n_ctx = UInt32(want)
        c.n_batch = UInt32(r.nBatch)
        c.n_ubatch = UInt32(r.nUBatch)
        c.n_threads = Int32(max(1, r.nThreads)); c.n_threads_batch = Int32(max(1, r.nThreadsBatch))
        c.n_seq_max = 1
        func ggml(_ t: KVCacheType) -> ggml_type { switch t { case .f16: return GGML_TYPE_F16; case .q8_0: return GGML_TYPE_Q8_0; case .q4_0: return GGML_TYPE_Q4_0 } }
        c.type_k = ggml(r.cacheTypeK); c.type_v = ggml(r.cacheTypeV)
        switch r.flashAttn {
        case .auto: c.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
        case .enabled: c.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        case .disabled: c.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_DISABLED
        }
        let before = MemoryBudget.footprint()
        guard let made = llama_init_from_model(model, c) else { throw LlamaContextError.contextCreationFailed }
        let after = MemoryBudget.footprint()
        jobs.second = made
        jobs.secondCells = Int(llama_n_ctx(made))
        jobs.secondMB = after > before ? MemoryBudget.mb(after - before) : 0
        logger.info("[job] second context cells=\(jobs.secondCells) mb=\(jobs.secondMB)")
        return jobs.secondMB
    }

    func freeSecondContext() {
        if let s = jobs.second { dropNote(keepProgress: false); llama_free(s) }
        jobs.second = nil; jobs.secondCells = 0; jobs.secondMB = 0
    }

    /// Drops the build lane (its cells, its checkpoints, the second context) and the cached target: Reset, a model, persona or context
    /// change, a memory warning, a stopped-for-good job.
    /// The one entry the memory warning and the lane that sheds memory use (4.5): the running job stops (the flag), and the build lane, its
    /// checkpoints and the second context are dropped. Sequence 0 and its checkpoints are untouched.
    func shedBuild() {
        jobStop.set()
        discardJobs()
    }

    /// Bytes of the live system and rolling checkpoints: what the build's own two checkpoints will take.
    var liveCheckpointBytes: Int { [systemCheckpoint, rollingCheckpoint].reduce(0) { $0 + ($1?.data.count ?? 0) } }

    /// Bytes the build holds that dropping it frees: the second context (cells in sequence 1 of the shared buffer free nothing) and the
    /// build's own checkpoints.
    var buildSheddableBytes: Int {
        [jobs.build.system, jobs.build.rolling].reduce(0) { $0 + ($1?.data.count ?? 0) } + Int(jobs.secondMB * 1_048_576)
    }

    func discardJobs() {
        dropNote(keepProgress: false)
        if let context, let mem = llama_get_memory(context), hasSideSequence { _ = llama_memory_seq_rm(mem, 1, -1, -1) }
        jobs.build = BuildLane()
        jobs.resolved = nil
        freeSecondContext()
    }

    /// Only for the deinit: frees what the build lane holds.
    nonisolated static func freeJobContext(_ s: OpaquePointer?) { if let s { llama_free(s) } }

    // MARK: Resolving a target

    private func tokens(of text: String, images: [VisionImage], addSpecial: Bool) throws -> (entries: [KVEntry], chunks: PromptChunks?) {
        let k = MediaMarker.count(in: text)
        if k == 0 { return (KVEntries.text(Self.tokenize(vocab, text, addSpecial: addSpecial)), nil) }
        guard k <= images.count, let vision, vision.isLoaded else { throw JobError.noTarget }
        let pc = try vision.tokenize(text: text, addSpecial: addSpecial, images: Array(images[0..<k]))
        return (pc.entries, pc)
    }

    /// The boundary of the target in tokens: the longest common token prefix of the two renders, never past the shared text, and never an
    /// image entry last. nil when there is nothing to read ahead.
    private func resolve(_ t: JobTarget) throws -> ResolvedTarget? {
        let key = t.key
        if let r = jobs.resolved, r.key == key { return r }
        let a = try tokens(of: t.renderA, images: t.images, addSpecial: t.addSpecial)
        let b = try tokens(of: t.renderB, images: t.images, addSpecial: t.addSpecial)
        let p = try tokens(of: t.prefixText, images: t.images, addSpecial: t.addSpecial)
        let common = KVEntries.commonPrefix(a.entries, b.entries, limit: Int.max)
        var boundary = min(common, p.entries.count)
        while boundary > 0, a.entries[boundary - 1].isImage { boundary -= 1 }
        guard boundary > 0 else { return nil }
        let entries = Array(a.entries[0..<boundary])
        var marks: [(entry: Int, kind: CheckpointKind)] = []
        func mark(_ text: String?, _ kind: CheckpointKind) {
            guard let text, !text.isEmpty, let h = try? tokens(of: text, images: t.images, addSpecial: t.addSpecial) else { return }
            let n = h.entries.count
            guard n > 0, n <= boundary, Array(entries[0..<n]) == h.entries, !(h.entries.last?.isImage ?? false) else { return }
            marks.append((n, kind))
        }
        mark(t.hints.systemText, .system)
        mark(t.hints.historyText, .rolling)
        // The history ends where the target ends: a checkpoint there is what the next turn restores.
        if !marks.contains(where: { $0.kind == .rolling }) { marks.append((boundary, .rolling)) }
        marks.sort { $0.entry < $1.entry }
        let r = ResolvedTarget(key: key, entries: entries, chunks: a.chunks, marks: marks)
        jobs.resolved = r
        return r
    }

    // MARK: Lanes

    private func place(_ lane: JobLane) -> (ctx: OpaquePointer, seq: Int32)? {
        guard let context else { return nil }
        switch lane {
        case .live: return (context, 0)
        case .build:
            switch jobs.mechanism {
            case .sharedCells: return hasSideSequence ? (context, 1) : nil
            case .secondContext: return jobs.second.map { ($0, 0) } ?? (hasSideSequence ? (context, 1) : nil)   // refused at the trigger: shared cells
            default: return nil
            }
        }
    }

    private func clearSeq(_ ctx: OpaquePointer, _ seq: Int32) {
        guard let mem = llama_get_memory(ctx) else { return }
        _ = llama_memory_seq_rm(mem, seq, -1, -1)
    }

    private func takeCheckpoint(_ ctx: OpaquePointer, seq: Int32, target: ResolvedTarget, count: Int, positions: Int) -> StateCheckpoint? {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let size = llama_state_seq_get_size(ctx, seq)
        guard size > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: size)
        let wrote = data.withUnsafeMutableBufferPointer { llama_state_seq_get_data(ctx, $0.baseAddress, $0.count, seq) }
        guard wrote == size else { return nil }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        snapshotCount += 1
        return StateCheckpoint(tokens: count, hash: KVEntries.hash(target.entries, count: count), data: data, positions: positions, copyMs: ms)
    }

    private func hasCheckpoint(_ ck: StateCheckpoint?, tokens n: Int, target: ResolvedTarget) -> Bool {
        guard let ck, ck.tokens == n else { return false }
        return ck.hash == KVEntries.hash(target.entries, count: n)
    }

    /// Goes back to the last point the lane still matches the target (4.4, the check before every chunk): models that can trim use
    /// `seq_rm`; the others restore the newest checkpoint at or before it (the system block's, or the last exchange boundary's), else
    /// start over. Returns the entries now resident.
    private func rewind(_ lane: JobLane, ctx: OpaquePointer, seq: Int32, target: ResolvedTarget, to common: Int, progress p: inout JobProgress) -> Int {
        let held = lane == .live ? kvEntries : jobs.build.entries
        func finish(_ n: Int, restored: CheckpointKind? = nil) -> Int {
            let e = Array(target.entries[0..<n])
            if lane == .live { kvEntries = e; kvExtraCells = KVEntries.extraCells(e) } else { jobs.build.entries = e }
            p.backedFrom = held.count; p.backedTo = n; p.restored = restored
            return n
        }
        guard common > 0 else { clearSeq(ctx, seq); return finish(0) }
        let at = KVEntries.positions(target.entries, count: common)
        if trimsInPlace, let mem = llama_get_memory(ctx) {
            if llama_memory_seq_rm(mem, seq, Int32(at), -1) { return finish(common) }
            trim.refuse()
        }
        var pool: [(CheckpointKind, StateCheckpoint)] = []
        if lane == .live {
            pool = [(.rolling, rollingCheckpoint), (.beforeLastFrame, beforeLastFrameCheckpoint), (.turn, turnCheckpoint), (.system, systemCheckpoint)].compactMap { k, c in c.map { (k, $0) } }
        } else {
            pool = [(.rolling, jobs.build.rolling), (.system, jobs.build.system), (.system, systemCheckpoint)].compactMap { k, c in c.map { (k, $0) } }
        }
        for (kind, ck) in pool.sorted(by: { $0.1.tokens > $1.1.tokens }) where ck.tokens > 0 && ck.tokens <= common {
            guard KVEntries.hash(target.entries, count: ck.tokens) == ck.hash,
                  ck.positions == 0 || ck.positions == KVEntries.positions(target.entries, count: ck.tokens) else { continue }
            clearSeq(ctx, seq)
            let wrote = ck.data.withUnsafeBufferPointer { llama_state_seq_set_data(ctx, $0.baseAddress, $0.count, seq) }
            if wrote > 0 { return finish(ck.tokens, restored: kind) }
        }
        clearSeq(ctx, seq)
        return finish(0)
    }

    // MARK: Reading

    /// Reads the next chunk(s) of `target` into `lane`, at most `maxChunks`, checking the stop flag before each. The lane first goes back
    /// to where it still matches the target (history that changed, an edited persona); everything it keeps is kept for the next call.
    /// A turn in flight, a suspend (the app resigning active) and the stop flag end the call without touching sequence 0's validity.
    func jobAdvance(_ lane: JobLane, target: JobTarget, maxChunks: Int = 1) throws -> JobProgress {
        var p = JobProgress()
        guard let nCtx = context.map({ Int(llama_n_ctx($0)) }) else { throw LlamaContextError.contextCreationFailed }
        guard !cancelState.hasFailed else { p.stopped = true; return p }   // the backend is in error state: nothing decodes until the context is rebuilt
        guard let rt = try resolve(target) else { throw JobError.noTarget }
        p.total = rt.entries.count
        guard let (ctx, seq) = place(lane) else { throw JobError.noLane }
        if lane == .build { dropNote(keepProgress: false) }   // a note job in this place yields it: the step comes first (4.5 order)
        let laneCells = lane == .build && jobs.mechanism == .secondContext ? Int(llama_n_ctx(ctx)) : nCtx
        guard !turnLive, !jobStop.isSet, !cancelState.isSuspended else { p.stopped = true; p.done = jobResident(lane); return p }

        if lane == .live, !prefixValid {   // dirty cells after an aborted turn: nothing of them can be trusted
            clearSeq(ctx, seq); kvEntries = []; kvExtraCells = 0; prefixValid = true
        }
        let held = lane == .live ? kvEntries : jobs.build.entries
        var done = KVEntries.commonPrefix(held, rt.entries, limit: rt.entries.count)
        if held.count > done { done = rewind(lane, ctx: ctx, seq: seq, target: rt, to: done, progress: &p) }
        if lane == .live, let limit = target.readLimit, rt.entries.count - done > limit { p.refused = true; p.done = done; return p }
        func store(_ n: Int) {
            let e = Array(rt.entries[0..<n])
            if lane == .live { kvEntries = e; kvExtraCells = KVEntries.extraCells(e) } else { jobs.build.entries = e }
        }
        if done != (lane == .live ? kvEntries : jobs.build.entries).count { store(done) }

        var nPast = KVEntries.positions(rt.entries, count: done)
        let started = DispatchTime.now().uptimeNanoseconds
        while done < rt.entries.count, p.chunks < maxChunks {
            if jobStop.isSet || cancelState.isSuspended || turnLive { p.stopped = true; break }
            let c0 = DispatchTime.now().uptimeNanoseconds
            var rc: Int32
            var cells = 0, count = 0
            if case .image(let id, let tokens, _) = rt.entries[done] {
                guard KVEntries.cells(rt.entries, count: done) + tokens < laneCells, let vision, let chunk = rt.chunks?.imageChunks[done] else { p.noRoom = true; break }
                guard cancelState.enterDecode() else { p.stopped = true; break }
                do {
                    let r = try vision.decodeImage(chunk: chunk, id: id, lctx: ctx, nPast: nPast, nBatch: chunkSize, seq: seq)
                    rc = r.rc
                    if rc == 0 { nPast = r.newNPast }
                } catch {
                    cancelState.exitDecode()
                    throw error
                }
                cancelState.exitDecode()
                cells = tokens; count = 1
            } else {
                var end = done
                let markEnd = rt.marks.first(where: { $0.entry > done })?.entry ?? Int.max
                let limit = min(rt.entries.count, done + chunkSize)
                while end < limit, end < markEnd, !rt.entries[end].isImage { end += 1 }
                guard KVEntries.cells(rt.entries, count: done) + (end - done) < laneCells else { p.noRoom = true; break }
                batch.n_tokens = 0
                for i in done..<end {
                    guard case .text(let tok) = rt.entries[i] else { continue }
                    let k = Int(batch.n_tokens)
                    batch.token[k] = tok
                    batch.pos[k] = Int32(nPast + (i - done))
                    batch.n_seq_id[k] = 1
                    batch.seq_id[k]![0] = seq
                    batch.logits[k] = 0
                    batch.n_tokens += 1
                }
                guard cancelState.enterDecode() else { p.stopped = true; break }
                rc = llama_decode(ctx, batch)
                llama_synchronize(ctx)   // a chunk is timed to the end of its GPU work: the stop latency is that time
                cancelState.exitDecode()
                if rc == 0 { nPast += end - done }
                cells = end - done; count = end - done
            }
            if rc == 1 { p.noRoom = true; break }   // no slot for the chunk in the cells the lane may use
            if rc == 2 || (rc != 0 && cancelState.isAborted) { p.stopped = true; break }
            guard rc == 0 else {
                // A failed decode leaves the lane in an unknown state: it starts over.
                clearSeq(ctx, seq); store(0); if lane == .live { prefixValid = true }
                cancelState.markFailed()
                logger.error("[job] decode_failed rc=\(rc) lane=\(lane.rawValue) done=\(done)")
                throw LlamaContextError.decodeFailed
            }
            done += count
            store(done)
            p.tokensRead += count; p.cellsRead += cells; p.chunks += 1
            WorkProgress.tick()
            p.maxChunkMs = max(p.maxChunkMs, Double(DispatchTime.now().uptimeNanoseconds - c0) / 1e6)
            // Models that cannot trim take the system and exchange-boundary checkpoints where the target has them.
            if !trimsInPlace, let m = rt.marks.first(where: { $0.entry == done }) {
                let have = lane == .live ? (m.kind == .system ? systemCheckpoint : rollingCheckpoint) : (m.kind == .system ? jobs.build.system : jobs.build.rolling)
                if !hasCheckpoint(have, tokens: done, target: rt),
                   let ck = takeCheckpoint(ctx, seq: seq, target: rt, count: done, positions: nPast) {
                    switch (lane, m.kind) {
                    case (.live, .system): systemCheckpoint = ck
                    case (.live, _): rollingCheckpoint = ck
                    case (.build, .system): jobs.build.system = ck
                    case (.build, _): jobs.build.rolling = ck
                    }
                }
            }
        }
        p.ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        p.done = done
        p.complete = done == rt.entries.count
        if p.complete { p.stopped = false }
        if lane == .live { nCur = Int32(nPast) }
        return p
    }

    // MARK: Mechanism 1: in place

    /// Mechanism 1 (4.4): sequence 0 is rewritten in place to `target`. The entries the target dropped from the front of the history are
    /// removed (`seq_rm`), what follows is moved back by the removed length (position shift), and the target's new entries (the notes
    /// that join the memory block) are read into the gap. Returns nil when the cache refuses a step: the caller then keeps the prompt as
    /// it is and the next turn reads what it needs. The prompt must be the live one (a turn that is not in flight).
    func jobRewriteInPlace(target: JobTarget) throws -> JobProgress? {
        var p = JobProgress()
        guard !jobStop.isSet, !cancelState.isSuspended else { return nil }
        guard let context, let mem = llama_get_memory(context), let rt = try resolve(target) else { throw JobError.noTarget }
        guard !turnLive, prefixValid, !kvEntries.isEmpty, jobs.mechanism == .inPlace, llama_memory_can_shift(mem) else { return nil }
        let old = kvEntries
        let a = KVEntries.commonPrefix(old, rt.entries, limit: min(old.count, rt.entries.count))
        // The common tail: what follows the changed span is the same in both.
        var tail = 0
        while tail < old.count - a, tail < rt.entries.count - a, old[old.count - 1 - tail] == rt.entries[rt.entries.count - 1 - tail] { tail += 1 }
        let removed = old.count - a - tail
        let inserted = rt.entries.count - a - tail
        guard tail > 0, removed > 0 || inserted > 0 else { return nil }
        let removedPos = KVEntries.positions(old, count: a + removed) - KVEntries.positions(old, count: a)
        let insertedEntries = Array(rt.entries[a..<(a + inserted)])
        let insertedPos = KVEntries.positions(insertedEntries)
        guard !insertedEntries.contains(where: \.isImage) else { return nil }
        let from = Int32(KVEntries.positions(old, count: a))
        let started = DispatchTime.now().uptimeNanoseconds
        guard llama_memory_seq_rm(mem, 0, from, from + Int32(removedPos)) else { return nil }
        let shift = Int32(insertedPos - removedPos)
        if shift != 0 { llama_memory_seq_add(mem, 0, from + Int32(removedPos), -1, shift) }
        var nPast = Int(from)
        var i = 0
        while i < insertedEntries.count {
            let end = min(insertedEntries.count, i + chunkSize)
            batch.n_tokens = 0
            for j in i..<end {
                guard case .text(let tok) = insertedEntries[j] else { continue }
                let k = Int(batch.n_tokens)
                batch.token[k] = tok; batch.pos[k] = Int32(nPast + (j - i)); batch.n_seq_id[k] = 1; batch.seq_id[k]![0] = 0; batch.logits[k] = 0
                batch.n_tokens += 1
            }
            guard cancelState.enterDecode() else { invalidateAfterJob(); return nil }
            let rc = llama_decode(context, batch)
            cancelState.exitDecode()
            guard rc == 0 else { invalidateAfterJob(); return nil }
            nPast += end - i
            p.tokensRead += end - i
            i = end
        }
        kvEntries = rt.entries
        kvExtraCells = KVEntries.extraCells(rt.entries)
        // The checkpoints belonged to the old prompt: their hashes no longer match, and none is taken for models that can trim.
        turnCheckpoint = nil; beforeLastFrameCheckpoint = nil; rollingCheckpoint = nil
        p.done = rt.entries.count; p.total = rt.entries.count; p.complete = true
        p.ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        return p
    }

    /// A step of an in-place rewrite failed half-way: the live cells are in an unknown state, the next turn starts over.
    private func invalidateAfterJob() {
        if let context, let mem = llama_get_memory(context) { _ = llama_memory_seq_rm(mem, 0, -1, -1) }
        kvEntries = []; kvExtraCells = 0; prefixValid = true
    }

    // MARK: Swap

    /// Moves the finished build to sequence 0 (4.4). The token ids are compared first: the build must hold exactly `target`. The turn
    /// that arrives during the swap waits (the actor); `report.ms` is that wait. Checkpoints for sequence 0 are those the build took.
    func jobSwap(target: JobTarget) throws -> JobSwapReport? {
        guard !jobStop.isSet, !cancelState.isSuspended else { return nil }   // a turn started or the app resigned: sequence 0 stays as the turn was fitted on it
        guard let context, let rt = try resolve(target), !turnLive, jobs.build.entries == rt.entries,
              let (src, srcSeq) = place(.build), let memMain = llama_get_memory(context) else { return nil }
        let started = DispatchTime.now().uptimeNanoseconds
        let positions = KVEntries.positions(rt.entries)
        var way = jobs.swapWay
        if jobs.mechanism == .secondContext { way = jobs.second != nil ? .contextStateCopy : .stateCopy }
        func copyState() -> Bool {
            let size = llama_state_seq_get_size(src, srcSeq)
            guard size > 0 else { return false }
            var data = [UInt8](repeating: 0, count: size)
            guard data.withUnsafeMutableBufferPointer({ llama_state_seq_get_data(src, $0.baseAddress, $0.count, srcSeq) }) == size else { return false }
            _ = llama_memory_seq_rm(memMain, 0, -1, -1)
            return data.withUnsafeBufferPointer { llama_state_seq_set_data(context, $0.baseAddress, $0.count, 0) } > 0
        }
        var ok: Bool
        switch way {
        case .seqCopy where jobs.mechanism == .sharedCells:
            _ = llama_memory_seq_rm(memMain, 0, -1, -1)
            llama_memory_seq_cp(memMain, srcSeq, 0, -1, -1)
            ok = true
        default:
            ok = copyState()
        }
        // Every way is verified: sequence 0 ends at the position the build ended at.
        ok = ok && Int(llama_memory_seq_pos_max(memMain, 0)) == positions - 1
        guard ok else {
            // Sequence 0 may be half-written: it is cleared and the next turn reads what it needs.
            _ = llama_memory_seq_rm(memMain, 0, -1, -1)
            kvEntries = []; kvExtraCells = 0; prefixValid = true
            discardJobs()
            throw JobError.swapFailed(way.label)
        }
        kvEntries = rt.entries
        kvExtraCells = KVEntries.extraCells(rt.entries)
        nCur = Int32(positions)
        prefixValid = true
        // The checkpoints of the old prompt are gone with it; the build's own are now sequence 0's.
        if let s = jobs.build.system, s.hash == KVEntries.hash(rt.entries, count: s.tokens) { systemCheckpoint = s }
        else if let s = systemCheckpoint, s.tokens > rt.entries.count || s.hash != KVEntries.hash(rt.entries, count: s.tokens) { systemCheckpoint = nil }
        rollingCheckpoint = jobs.build.rolling
        turnCheckpoint = nil; beforeLastFrameCheckpoint = nil
        discardJobs()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
        logger.info("[job] swap way=\(way.label) ms=\(String(format: "%.1f", ms)) entries=\(rt.entries.count)")
        return JobSwapReport(way: way, ms: ms, entries: rt.entries.count, positions: positions)
    }
}
