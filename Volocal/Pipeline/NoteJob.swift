import Foundation

private let logger = VLog.logger("idle")

/// One request of the note job: the fixed prompt and the source, and the bound on what comes back (4.3).
struct NoteRequest: Equatable, Sendable {
    var system: String
    var user: String
    /// The most tokens the writer may generate: `CompactionJob.maxOutputTokens` of the source.
    var maxTokens: Int
    /// The request is for a note job: an answer that comes without its `FACTS:` lines is continued once (the roll-up jobs keep no fact lines).
    var facts = false
}

struct NoteOutput: Equatable, Sendable {
    var text: String
    /// The writer ended the text itself; false = the bound cut it off.
    var finished: Bool
    /// The writer's own count of the generated tokens, when it has one (a server's reported usage).
    var tokens: Int?
}

enum NoteWriteResult: Equatable, Sendable {
    case written(NoteOutput)
    /// A stop request ended the job; its progress is kept by the writer where it can be.
    case stopped
    /// The writer could not take the request now (no model loaded, no room in the cells): another writer, or a later break.
    case unavailable(String)
    case failed(String)
}

/// Who writes a note: the model that answers (4.3). Local turns, the local model; remote turns, the remote model with a plain request.
@MainActor
protocol NoteWriter: AnyObject {
    /// `local` or `remote`.
    var route: String { get }
    /// The model that writes: the local model file, or `remote:<model name>`. A note records it; `c` is kept per writer model.
    var modelID: String? { get }
    /// The calibration file's `c` for this model (the catalog models' planted-fact measurement), when it has one.
    var calibratedChunk: Int? { get }
    /// The most tokens a request (its prompt and its bound) may take in this writer now, counted with the tokenizer `NoteJob` is given; nil when
    /// the writer has no limit it can state.
    func promptCapacity() async -> Int?
    func write(_ request: NoteRequest, stop: IdleStop) async -> NoteWriteResult
    /// Which condition ended the last stopped write, when the writer can say.
    var lastStop: String? { get }
}

extension NoteWriter { var lastStop: String? { nil } }

extension NoteWriter {
    func promptCapacity() async -> Int? { nil }
}

/// Order 30 (4.5): writes the notes. At every break the final exchanges that have no note yet are noted, one chunk at a time; a backlog is cut at
/// exchange boundaries into consecutive chunks of at most `c` (4.3). Notes and the facts of their job are saved in one transaction and the
/// next job starts from there, so the notes always form a prefix of the timeline. A stopped job keeps nothing but what the writer keeps
/// (its generation resumes where it stopped) and the next break starts it again.
@MainActor
final class NoteJob: IdleJob {
    nonisolated static let jobName = "notes"
    let name = NoteJob.jobName
    let order = 30
    let usesChatModel = true

    private let store: TimelineStore
    /// The writers for a chunk, in order, given the route that answered its exchanges (`local`, `remote`; nil when no reply row says).
    private let writers: (String?) -> [NoteWriter]
    private let count: (String) -> Int
    private let lastFinal: () -> Bool
    /// A compaction step is due or in progress: it uses the second place first (4.5 order), so no note job starts.
    private let stepPending: () async -> Bool
    private let onWritten: () -> Void
    /// The user's memory-writing rules that are on, in list order (4.13); read at every request, so a change affects the notes written afterwards.
    private let rules: () -> [String]
    /// Told how many of the memory-writing rules went into the last request (the Rules tab and the harness show the rest as left out).
    private let onRulesUsed: (Int) -> Void

    // What the last passes did, for the harness and the checks.
    private(set) var accepted = 0
    private(set) var rejections: [String: Int] = [:]
    private(set) var failures = 0
    /// How often a writer could not take a request, by the reason it gave (the harness shows why no note was written).
    private(set) var unavailable: [String: Int] = [:]
    /// How the passes of the job ended without writing a note, by reason (the harness shows where a pass went).
    private(set) var exits: [String: Int] = [:]
    private func ended(_ why: String) { exits[why, default: 0] += 1 }
    private(set) var factsSaved = 0
    private(set) var jobs: [[String: Any]] = []
    /// The system prompt of the last request: the harness shows that the memory-writing rules are in it (and, with none on, that it is the fixed prompt).
    private(set) var lastSystem: String?
    /// How many memory-writing rules the last request carried.
    private(set) var rulesUsed: Int?
    /// The first rows of the exchanges tried joined with the next one and back as a single exchange: one still not shorter than its source is carried (4.3).
    private var joinedThenRefused: Set<Int64> = []
    /// `c` per writer model, read from the store on first use.
    private var sizes: [String: NoteChunkSize] = [:]
    /// After a rejection the next attempt at the same head takes this many exchanges.
    private var override: (first: Int64, count: Int)?
    /// A chunk that could not be made shorter than its source with every exchange there is: waits for one more.
    private var waitingFor: (first: Int64, available: Int)?

    init(store: TimelineStore, writers: @escaping (String?) -> [NoteWriter], count: @escaping (String) -> Int, lastFinal: @escaping () -> Bool,
         stepPending: @escaping () async -> Bool = { false }, onWritten: @escaping () -> Void = {}, rules: @escaping () -> [String] = { [] },
         onRulesUsed: @escaping (Int) -> Void = { _ in }) {
        self.rules = rules
        self.onRulesUsed = onRulesUsed
        self.store = store
        self.writers = writers
        self.count = count
        self.lastFinal = lastFinal
        self.stepPending = stepPending
        self.onWritten = onWritten
    }

    // MARK: What is next

    struct Plan {
        var chunk: [CompactionJob.Exchange]
        var available: Int
        /// The oldest run is whole (a Reset marker closes it): no exchange will ever join it.
        var closed = false
        var source: String
        var sourceTokens: Int
    }

    /// `c` of a writer's model (4.3), read from the store on first use. The roll-up jobs (T05) size their input with the same value.
    func size(for writer: NoteWriter) async -> NoteChunkSize {
        guard let id = writer.modelID else { return NoteChunkSize(learned: nil, calibrated: writer.calibratedChunk) }
        if let s = sizes[id] { return s }
        let learned = await store.metaValue(NoteChunkSize.key(model: id)).flatMap(Int.init)
        let s = NoteChunkSize(learned: learned, calibrated: writer.calibratedChunk)
        sizes[id] = s
        return s
    }

    /// The oldest run's exchanges without a note, as the next chunk: as many whole exchanges as fit `c`, at least one.
    func nextPlan(limit: Int?) async -> Plan? {
        let after = (try? await store.lastNotedSeq()) ?? 0
        var asked = 2
        while true {
            guard let rows = try? await store.turns(fromSeq: after + 1, limit: asked) else { return nil }
            let exhausted = rows.count < asked
            var runs = CompactionJob.exchanges(rows: rows, lastFinal: lastFinal())
            // Rows that stopped short of the end of the timeline may stop inside the last exchange: it is whole only when more rows were read.
            if !exhausted, var last = runs.popLast() { last.removeLast(); if !last.isEmpty { runs.append(last) } }
            // The rows read show the chunk when the oldest run has an exchange past it (or there are no more rows).
            let run = runs.first ?? []
            let head = run.first?.firstSeq
            let forced = override.flatMap { $0.first == head ? $0.count : nil }
            let chunk = CompactionJob.nextChunk(runs: runs, limit: limit, exchangeCount: forced) { count(CompactionJob.source(of: [$0])) }
            if !chunk.isEmpty, exhausted || run.count > chunk.count || runs.count > 1 {
                let source = CompactionJob.source(of: chunk)
                if let w = waitingFor, w.first == chunk.first?.firstSeq, run.count <= w.available { return nil }
                return Plan(chunk: chunk, available: run.count, closed: runs.count > 1, source: source, sourceTokens: count(source))
            }
            if exhausted { return nil }
            asked *= 2
        }
    }

    func hasWork() async -> Bool {
        guard let first = writers(nil).first, !(await stepPending()) else { return false }
        let limit = await size(for: first).limit
        return await nextPlan(limit: limit) != nil
    }

    // MARK: Running

    func run(stop: IdleStop) async -> Bool {
        var worked = false
        // The chunks this pass had refused: a remedy of 4.3 (split into single exchanges, or one more exchange) goes on in the same pass while it
        // changes what is asked; a chunk already refused in this pass is not asked again (the pass ends, the next break retries).
        var refused = Set<String>()
        while !stop.requested {
            guard let probe = writers(nil).first else { ended("noWriter"); return worked }
            guard !(await stepPending()) else { ended("stepPending"); return worked }
            guard let plan = await nextPlan(limit: await size(for: probe).limit) else { ended("noPlan"); return worked }
            guard !refused.contains("\(plan.chunk[0].firstSeq)/\(plan.chunk.count)") else { ended("refusedChunk"); return worked }
            // The model that answered the exchanges writes the note (4.3): its route is the one the reply rows were saved with.
            let route = plan.chunk.flatMap(\.rows).last(where: { $0.role == .assistant })?.meta.route
            let ws = writers(route)
            guard let first = ws.first else { ended("noWriterForRoute"); return worked }
            var size = await size(for: first)
            // The memory-writing rules that go in are the first, whole, in list order, that fit beside a single exchange of the chunk (4.13); a
            // chunk that does not fit the first writer with them is retried as single exchanges, as after a rejection.
            let all = rules()
            let single = CompactionJob.source(of: [plan.chunk[0]])
            if plan.chunk.count > 1, let cap = await first.promptCapacity() {
                let r = await NoteWriting.build(for: first, source: plan.source, sourceTokens: plan.sourceTokens, unit: single, rules: all, facts: true, count: count).0
                if count(r.system) + count(r.user) + r.maxTokens >= cap { override = (plan.chunk[0].firstSeq, 1); continue }
            }
            let t0 = IdleWork.clock()
            let attempt = await NoteWriting.attempt(ws, stop: stop, build: { await NoteWriting.build(for: $0, source: plan.source, sourceTokens: plan.sourceTokens, unit: single, rules: all, facts: true, count: count) },
                                                    sent: { [self] r, used in lastSystem = r.system; rulesUsed = used; onRulesUsed(used) })
            failures += attempt.failures
            for w in attempt.unavailable { unavailable[w, default: 0] += 1 }
            guard case .written(let output, let by) = attempt.result else {   // stopped, or every writer refused: the next break tries again
                if case .stopped = attempt.result { ended("writerStopped" + (attempt.stoppedBy.map { ": " + $0 } ?? (stop.requested ? ": idleStop" : ""))) } else { ended("refused") }
                return worked
            }
            let seconds = IdleWork.clock() - t0
            let chunk = plan.chunk
            var record: [String: Any] = ["exchanges": chunk.count, "sourceTokens": plan.sourceTokens, "seconds": seconds, "route": by.route,
                                         "first": chunk[0].firstSeq, "last": chunk[chunk.count - 1].lastSeq, "cut": !output.finished, "output": output.text]
            var rejection: CompactionJob.Rejection?
            var kept: CompactionJob.Parsed?
            switch CompactionJob.verdict(output, source: plan.source, sourceTokens: plan.sourceTokens, count: count, joinable: plan.available > chunk.count, names: (rulesUsed ?? 0) == 0) {
            case .failure(let r):
                // A single exchange cannot be split further and the writer would answer the same again: it keeps what passes of the output, else its own text (4.3).
                if chunk.count == 1, CompactionJob.carriesOnRejection(r) || (r == .notShorter && (joinedThenRefused.contains(chunk[0].firstSeq) || (plan.available == 1 && plan.closed))) {
                    rejections[r.rawValue, default: 0] += 1
                    record["rejection"] = r.rawValue; record["carried"] = true
                    kept = CompactionJob.carried(output, source: plan.source, sourceTokens: plan.sourceTokens, count: count, names: (rulesUsed ?? 0) == 0)
                } else { rejection = r }
            case .success(let parsed): kept = parsed
            }
            if let parsed = kept {
                do {
                    let made = CompactionJob.entry(from: parsed, exchanges: chunk, model: by.modelID)
                    let r = try await store.putNote(made.entry, facts: made.facts)
                    factsSaved += r.facts.count
                    accepted += 1
                    override = nil; waitingFor = nil
                    if record["carried"] == nil {   // `c` is what the writer passed the checks with: a carried exchange is not that
                        size.accepted(sourceTokens: plan.sourceTokens)
                        if let id = by.modelID {
                            sizes[id] = size
                            if let c = size.learned { try? await store.setMetaValue(NoteChunkSize.key(model: id), String(c)) }
                        }
                    }
                    record["noteTokens"] = count(parsed.note); record["facts"] = r.facts.count; record["accepted"] = true
                    remember(record)
                    onWritten()
                    worked = true
                    continue
                } catch {
                    failures += 1
                    logger.error("[notes] save failed: \(String(describing: error))")
                    return worked
                }
            }
            // Rejected: nothing is saved; the remedy of 4.3 is tried in this pass, and a request that would repeat one already refused ends it.
            let r = rejection!
            rejections[r.rawValue, default: 0] += 1
            record["accepted"] = false; record["rejection"] = r.rawValue
            remember(record)
            let head = chunk[0].firstSeq
            switch r {
            case .notShorter, .noWholeSentence:
                // A note that is not shorter than its source asks for a longer source: the next exchange joins the chunk, and a joined chunk that is refused
                // too takes one more, up to the exchanges there are (4.3). Splitting it would ask again for the single exchange that was refused, for ever.
                if plan.available > chunk.count { override = (head, chunk.count + 1) } else { waitingFor = (head, plan.available) }
            case _ where chunk.count > 1:
                joinedThenRefused.insert(head)   // the exchange was tried with the next one beside it and the pair failed a content check
                override = (head, 1)   // a chunk that fails a content check is retried at a later break split into its single exchanges (4.3)
            default:
                override = (head, 1)
            }
            logger.info("[notes] rejected \(r.rawValue) exchanges=\(chunk.count) source_tokens=\(plan.sourceTokens)")
            refused.insert("\(head)/\(chunk.count)")
            continue
        }
        return worked
    }

    private func remember(_ record: [String: Any]) {
        jobs.append(record)
    }

    /// Reset chat or a model/persona/context change: the remedies of a rejection were for a conversation or model that is gone.
    func discardProgress() {
        override = nil; waitingFor = nil; joinedThenRefused = []
        // What the writer wrote came from the conversation that is gone: the counts of the jobs stay, the text does not.
        jobs = jobs.map { var r = $0; r["output"] = nil; return r }
    }

    func chunkSize(model: String) -> NoteChunkSize? { sizes[model] }

    var json: [String: Any] {
        ["accepted": accepted, "rejections": rejections, "failures": failures, "unavailable": unavailable, "exits": exits, "facts": factsSaved,
         "c": sizes.mapValues { $0.limit ?? NSNull() as Any }, "jobs": jobs, "lastSystem": lastSystem ?? NSNull(), "rulesUsed": rulesUsed ?? NSNull()]
    }
}

/// Hands a request to the writers in order and returns the first answer (4.3: the model that answers writes, the local model when a request
/// fails). The note job and the roll-up jobs write through it.
@MainActor
enum NoteWriting {
    enum Result {
        case written(NoteOutput, NoteWriter)
        /// A stop request ended the job.
        case stopped
        /// Every writer was unavailable or failed.
        case refused
    }
    struct Attempt {
        var result: Result
        /// Writers that failed (not merely unavailable).
        var failures: Int
        /// Why each writer that was unavailable could not take the request.
        var unavailable: [String] = []
        /// The condition that stopped the writer, when it said.
        var stoppedBy: String?
    }

    /// The request one writer gets, and how many of the memory-writing `rules` it carries (4.13): the first, whole, in list order, that fit beside
    /// `unit`, the smallest source the job can fall back to (a single exchange for the note job, a single note for a roll-up), in what that writer
    /// can take, counted with the writing model's tokenizer. THE rule selection of every job that writes a memory entry.
    static func build(for w: NoteWriter, source: String, sourceTokens: Int, unit: String, rules: [String], facts: Bool = false, count: (String) -> Int) async -> (NoteRequest, Int) {
        let used = CompactionJob.fittingRules(rules, source: unit, capacity: await w.promptCapacity(), count: count)
        var request = CompactionJob.request(source: source, sourceTokens: sourceTokens, rules: Array(rules.prefix(used)), framingTokens: count(CompactionJob.framing))
        request.facts = facts
        return (request, used)
    }

    /// Tries the writers in order with the request each is given; `sent` sees every request before it is written.
    static func attempt(_ writers: [NoteWriter], stop: IdleStop, build: (NoteWriter) async -> (NoteRequest, Int), sent: (NoteRequest, Int) -> Void = { _, _ in }) async -> Attempt {
        var failures = 0
        var why: [String] = []
        for w in writers {
            let (request, used) = await build(w)
            sent(request, used)
            switch await w.write(request, stop: stop) {
            case .written(let o): return Attempt(result: .written(o, w), failures: failures, unavailable: why)
            case .stopped: return Attempt(result: .stopped, failures: failures, unavailable: why, stoppedBy: w.lastStop)
            case .unavailable(let reason): why.append("\(w.route): \(reason)"); logger.info("[notes] \(w.route) unavailable: \(reason)")
            case .failed(let why): failures += 1; logger.warning("[notes] \(w.route) failed: \(why)")
            }
        }
        return Attempt(result: .refused, failures: failures, unavailable: why)
    }
}
