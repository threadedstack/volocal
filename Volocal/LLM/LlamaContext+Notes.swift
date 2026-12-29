import Foundation
import LlamaSwift

private let logger = VLog.logger("llm")

// The note job on the llama context (context plan 4.3, 4.4): a fixed prompt is read and a short text written in the same second place the
// build uses (a second sequence of the unified buffer, or sequence 0 of the second context), never touching a turn's state (`isGenerating`,
// `lastPrefix`, `historyStart`, the abort flag, `prefixValid`). A model whose proven mechanism changes sequence 0 in place has no second
// place: the job reads and writes behind the live prompt in the same sequence and cuts the cells off again (`seq_rm` of the tail, accepted
// for that model by C01), so the live prompt is left as it was.
//
// Each call does one unit of work (one prefill chunk, or one generated token) and returns, so a turn waits for no more than that unit
// (4.4: the stop latency is one chunk or one token) and the stop flag is read between units.

/// What a note job holds between calls.
struct NoteLane {
    /// The job's identity: the same prompt, bound and sampling resume where they stopped.
    var key: Int
    var prompt: [llama_token]
    var done = 0
    var generated: [llama_token] = []
    var bytes: [UInt8] = []
    var sampler: UnsafeMutablePointer<llama_sampler>?
    var maxTokens: Int
    /// Where the job's first position is: 0 in its own sequence, the live prompt's end behind sequence 0.
    var base: Int
    var inLiveSequence: Bool
    var finished = false
    /// The logits of the job's own last decode (one row of the vocabulary). The context keeps only its newest decode's output, so a
    /// decode of anyone else between two steps (prewarm, build, a turn) replaces it; the job samples from this copy, never from the context.
    var logits: [Float] = []
    /// A token the sampler took whose own decode has not run yet.
    var pending: llama_token?
    /// The candidate array `sample` fills, kept so a token allocates nothing.
    var candidates: [llama_token_data] = []
}

/// What one call of `jobWriteStep` found.
struct NoteStep: Sendable {
    /// The text written so far, and whether the model ended it (an end-of-generation token) rather than the bound.
    var text = ""
    var finished = false
    /// The model reached the bound: `maxTokens` generated.
    var boundReached = false
    /// The stop flag, a turn in flight or a suspend ended the call; the job's progress is kept (not in the live sequence).
    var stopped = false
    /// There are no cells for the job beside what the live prompt and a build hold.
    var noRoom = false
    var promptTokens = 0
    var generatedTokens = 0
    /// Tokens read by this call (a prefill chunk).
    var prefillTokens = 0
    /// Which condition ended a stopped step (the harness shows why a job that nobody stopped did not run).
    var stoppedBy: String?
    var complete: Bool { finished || boundReached }
}

extension LlamaContext {
    /// The place the job works in, and the cells it may use: the build's second place, else (a model that changes sequence 0 in place) the
    /// tail of sequence 0. nil when the model has no proven mechanism.
    private func notePlace() -> (ctx: OpaquePointer, seq: Int32, cells: Int, live: Bool)? {
        guard let context else { return nil }
        switch jobs.mechanism {
        case .sharedCells:
            guard hasSideSequence else { return nil }
            // A build in progress holds the second sequence: the job has no place until it is swapped or dropped.
            return (context, 1, jobs.build.entries.isEmpty ? Int(llama_n_ctx(context)) - liveCells : 0, false)
        case .secondContext:
            if let second = jobs.second { return (second, 0, jobs.build.entries.isEmpty ? Int(llama_n_ctx(second)) : 0, false) }
            guard hasSideSequence else { return nil }
            return (context, 1, jobs.build.entries.isEmpty ? Int(llama_n_ctx(context)) - liveCells : 0, false)
        case .inPlace:
            guard trimsInPlace else { return nil }
            return (context, 0, Int(llama_n_ctx(context)) - liveCells, true)
        case nil: return nil
        }
    }

    /// The cells a note job may use now; nil with no place for one.
    var noteCells: Int? { notePlace()?.cells }

    private var liveCells: Int { KVEntries.cells(prefixValid ? kvEntries : []) }

    /// The second sequence of the shared buffer holds a build or a note job, and the cells they take: a turn with no room beside them takes them (4.4).
    var sideInUse: Bool { !jobs.build.entries.isEmpty || (jobs.note.map { !$0.inLiveSequence } ?? false) }
    var sideCells: Int {
        KVEntries.cells(jobs.build.entries) + (jobs.note.map { $0.inLiveSequence ? 0 : $0.done + $0.generated.count } ?? 0)
    }

    /// Drops the note job: its cells go (all of them in its own sequence, the tail only in sequence 0) and its sampler is freed.
    /// `keepProgress` leaves a job that lives in its own sequence as it is (a stop), which resumes at the next break.
    func dropNote(keepProgress: Bool) {
        guard let lane = jobs.note else { return }
        if keepProgress, !lane.inLiveSequence { return }
        if let mem = context.flatMap({ llama_get_memory($0) }) {
            if lane.inLiveSequence { _ = llama_memory_seq_rm(mem, 0, Int32(lane.base), -1) }
            else if let p = notePlace() {
                if let m = llama_get_memory(p.ctx) { _ = llama_memory_seq_rm(m, p.seq, -1, -1) }
            }
        }
        if let s = lane.sampler { llama_sampler_free(s) }
        jobs.note = nil
    }

    /// The conditions that refuse or stop a job step, by name.
    func stopCondition() -> String {
        [turnLive ? "turnLive" : nil, jobStop.isSet ? "jobStop" : nil, cancelState.isSuspended ? "suspended" : nil].compactMap { $0 }.joined(separator: "+")
    }

    /// Whether a note job is in progress here (tests, harness).
    var noteInProgress: Bool { jobs.note != nil }

    /// One unit of the job. The prompt is tokenised with the model's own special-token handling (`addSpecial`); the output is bounded by
    /// `maxTokens` (4.3: the source's own size) and sampled with `sampling`. The same `prompt`, bound and sampling resume a job that was
    /// stopped. A finished or bounded job is cleared out of its cells before this returns it.
    func jobWriteStep(prompt: String, addSpecial: Bool, maxTokens: Int, sampling params: SamplingParams) throws -> NoteStep {
        var out = NoteStep()
        if cancelState.hasFailed { out.stopped = true; out.stoppedBy = "backendFailed"; return out }   // the backend is in error state: nothing decodes until the context is rebuilt
        guard let (ctx, seq, cells, live) = notePlace(), context != nil else { throw JobError.noLane }
        var h = Hasher(); h.combine(prompt); h.combine(maxTokens); h.combine(addSpecial); h.combine(params.temperature); h.combine(params.seed)
        let key = h.finalize()
        if jobs.note?.key != key { dropNote(keepProgress: false) }
        if jobs.note == nil {
            guard !turnLive, !jobStop.isSet, !cancelState.isSuspended else { out.stopped = true; out.stoppedBy = stopCondition(); return out }
            let tokens = Self.tokenize(vocab, prompt, addSpecial: addSpecial)
            out.promptTokens = tokens.count
            guard !tokens.isEmpty, tokens.count + maxTokens < cells else { out.noRoom = true; return out }
            let sampler = Self.makeSampler(vocab: vocab, params: params, seed: nil)
            jobs.note = NoteLane(key: key, prompt: tokens, sampler: sampler, maxTokens: maxTokens,
                                 base: live ? KVEntries.positions(prefixValid ? kvEntries : []) : 0, inLiveSequence: live)
        }
        guard var lane = jobs.note else { throw JobError.noLane }
        out.promptTokens = lane.prompt.count
        out.generatedTokens = lane.generated.count
        func store() { jobs.note = lane }
        func end() -> NoteStep {   // a finished or bounded job leaves no cells behind
            out.text = String(decoding: lane.bytes, as: UTF8.self)
            out.generatedTokens = lane.generated.count
            jobs.note = lane
            dropNote(keepProgress: false)
            return out
        }
        // A turn in flight, the stop flag or a suspend: a job in its own sequence keeps what it holds; one behind the live prompt gives its cells up.
        if turnLive || jobStop.isSet || cancelState.isSuspended {
            out.stopped = true; out.stoppedBy = stopCondition()
            store(); dropNote(keepProgress: true)
            out.text = String(decoding: lane.bytes, as: UTF8.self)
            return out
        }
        if lane.done < lane.prompt.count {
            // One prefill chunk; the last token of the prompt carries the logits the first sample reads.
            let end = min(lane.prompt.count, lane.done + chunkSize)
            batch.n_tokens = 0
            for i in lane.done..<end {
                let k = Int(batch.n_tokens)
                batch.token[k] = lane.prompt[i]
                batch.pos[k] = Int32(lane.base + i)
                batch.n_seq_id[k] = 1
                batch.seq_id[k]![0] = seq
                batch.logits[k] = i == lane.prompt.count - 1 ? 1 : 0
                batch.n_tokens += 1
            }
            guard cancelState.enterDecode() else { out.stopped = true; out.stoppedBy = "aborted"; store(); dropNote(keepProgress: true); return out }
            let rc = llama_decode(ctx, batch)
            llama_synchronize(ctx)
            cancelState.exitDecode()
            if rc == 1 { out.noRoom = true; store(); dropNote(keepProgress: false); return out }
            if rc == 2 || (rc != 0 && cancelState.isAborted) { out.stopped = true; out.stoppedBy = "decodeAborted"; store(); dropNote(keepProgress: true); return out }
            guard rc == 0 else {
                dropNote(keepProgress: false)
                cancelState.markFailed()
                logger.error("[job] note decode_failed rc=\(rc)")
                throw LlamaContextError.decodeFailed
            }
            WorkProgress.tick()
            out.prefillTokens = end - lane.done
            lane.done = end
            if end == lane.prompt.count { try keepLogits(ctx, in: &lane) }
            store()
            return out
        }

        // One generated token. A token sampled by an earlier step whose decode did not run (a stop) is decoded first: the sampler
        // already took it, so it is neither sampled nor counted again.
        if lane.generated.count >= lane.maxTokens, lane.pending == nil { out.boundReached = true; return end() }
        guard let sampler = lane.sampler else { throw JobError.noLane }
        let token: llama_token
        if let p = lane.pending { token = p } else {
            guard lane.logits.count == Int(llama_vocab_n_tokens(vocab)) else { dropNote(keepProgress: false); throw JobError.noLane }
            token = Self.sample(sampler, logits: lane.logits, candidates: &lane.candidates)
            if llama_vocab_is_eog(vocab, token) { lane.finished = true; out.finished = true; return end() }
            guard let piece = Self.pieceBytes(vocab, token).bytes else { lane.finished = true; out.finished = true; return end() }
            lane.generated.append(token)
            lane.bytes.append(contentsOf: piece)
            if lane.generated.count >= lane.maxTokens { out.boundReached = true; return end() }
            lane.pending = token
        }
        batch.n_tokens = 0
        batch.token[0] = token
        batch.pos[0] = Int32(lane.base + lane.prompt.count + lane.generated.count - 1)
        batch.n_seq_id[0] = 1
        batch.seq_id[0]![0] = seq
        batch.logits[0] = 1
        batch.n_tokens = 1
        guard cancelState.enterDecode() else { out.stopped = true; out.stoppedBy = "aborted"; store(); dropNote(keepProgress: true); return out }
        let rc = llama_decode(ctx, batch)
        cancelState.exitDecode()
        if rc == 1 { out.noRoom = true; store(); dropNote(keepProgress: false); return out }
        if rc == 2 || (rc != 0 && cancelState.isAborted) { out.stopped = true; out.stoppedBy = "decodeAborted"; store(); dropNote(keepProgress: true); return out }
        guard rc == 0 else {
            dropNote(keepProgress: false)
            cancelState.markFailed()
            logger.error("[job] note decode_failed rc=\(rc)")
            throw LlamaContextError.decodeFailed
        }
        WorkProgress.tick()
        lane.pending = nil
        try keepLogits(ctx, in: &lane)
        out.generatedTokens = lane.generated.count
        out.text = String(decoding: lane.bytes, as: UTF8.self)
        store()
        return out
    }

    /// Copies the output of the decode the job just ran (its last token carries the logits).
    private func keepLogits(_ ctx: OpaquePointer, in lane: inout NoteLane) throws {
        let n = Int(llama_vocab_n_tokens(vocab))
        guard let row = llama_get_logits_ith(ctx, -1) else { dropNote(keepProgress: false); throw LlamaContextError.decodeFailed }
        if lane.logits.count == n { lane.logits.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: row, count: n) } }
        else { lane.logits = Array(UnsafeBufferPointer(start: row, count: n)) }
    }

    /// `llama_sampler_sample` over saved logits: apply the chain, take the selected token, accept it.
    static func sample(_ sampler: UnsafeMutablePointer<llama_sampler>, logits: [Float], candidates: inout [llama_token_data]) -> llama_token {
        if candidates.count != logits.count {
            candidates = (0..<logits.count).map { llama_token_data(id: llama_token($0), logit: 0, p: 0) }
        }
        for i in 0..<logits.count { candidates[i].id = llama_token(i); candidates[i].logit = logits[i]; candidates[i].p = 0 }
        return candidates.withUnsafeMutableBufferPointer { buf in
            var arr = llama_token_data_array(data: buf.baseAddress, size: buf.count, selected: -1, sorted: false)
            llama_sampler_apply(sampler, &arr)
            let token = arr.data[Int(arr.selected)].id
            llama_sampler_accept(sampler, token)
            return token
        }
    }
}
