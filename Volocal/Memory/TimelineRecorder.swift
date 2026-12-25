import Foundation
import UIKit

private let logger = VLog.logger("timeline")

/// The pipeline's side of the saved conversation (context plan 4.8): numbers and saves each turn, restores the live
/// window at launch, writes the reset marker and erases. Rows are numbered here, synchronously, so a message knows
/// its id and `seq` at once; the writes then reach the store in that order through one queue and never block a turn.
@MainActor
final class TimelineRecorder: ObservableObject {
    static let shared = TimelineRecorder(store: TimelineStore())

    let store: TimelineStore
    /// What the Memory tab shows; refreshed on open, erase and `refreshStats()`.
    @Published private(set) var stats = TimelineStats()
    /// Writes that failed (logged, counted, never surfaced to the turn).
    @Published private(set) var writeErrors = 0
    /// Tool results saved with no call of their id in their step (logged; never expected).
    private(set) var toolStepMismatches = 0
    private(set) var isOpen = false
    /// Row number of the next saved turn.
    private(set) var nextSeq: Int64 = 1
    /// Empties the live window (set by the pipeline); called by `erase()`.
    var onErase: (() -> Void)?
    /// Called once the store has been erased (the notes and facts the prompt held are gone).
    var onErased: (() -> Void)?
    /// The saved topic phrases of the rules (context plan 4.13): settings, not memory, so Erase memory writes them back into the index.
    var topicPhrases: () -> [TopicPhrase] = { [] }
    #if DEBUG
    /// Harness `timeline_saving{on}`: off = turns are not saved (the on/off timing comparison of T01).
    var debugSavingOff = false
    #endif

    private typealias Op = @Sendable (TimelineStore) async throws -> Void
    private let ops: AsyncStream<Op>.Continuation
    private var lastRole: TimelineTurn.Role?
    private var backgroundObserver: NSObjectProtocol?

    init(store: TimelineStore) {
        self.store = store
        let (stream, continuation) = AsyncStream.makeStream(of: Op.self)
        ops = continuation
        Task.detached(priority: .utility) { [weak self] in
            for await op in stream {
                do { try await op(store) } catch {
                    logger.error("[timeline] write failed: \(String(describing: error))")
                    await self?.countWriteError()
                }
            }
        }
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [ops] _ in
            ops.yield { await $0.checkpoint() }
        }
    }

    deinit {
        ops.finish()
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
    }

    private func countWriteError() { writeErrors += 1 }

    // MARK: Open, restore

    /// Opens the store and continues the numbering after its last row. A store that cannot be opened is logged and
    /// counted: the conversation then runs unsaved, as before.
    func open() async {
        guard !isOpen else { return }
        do {
            try await store.open()
            nextSeq = try await store.lastSeq() + 1
            lastRole = try await store.lastTurns(limit: 1).last?.role
            isOpen = true
            await refreshStats()
        } catch {
            writeErrors += 1
            logger.error("[timeline] open failed: \(String(describing: error))")
        }
    }

    /// The live window as it was (context plan 4.1): the newest whole exchanges after the last reset marker whose token counts sum to at
    /// most `tokens` (the loaded or planned context), rebuilt through the same append path as live turns. A row's count is the one saved
    /// with it (`meta.tokens`); a row saved before counts existed is counted with the characters per token of the rows that have a
    /// count, or with its UTF-8 bytes when none has (a token is at least one byte, so this never takes more than fits). The provider
    /// then applies the exact history room, with the loaded tokenizer, to what is restored.
    func restoreWindow(tokens: Int) async -> [ConversationMessage] {
        await flush()
        // Every message is at least one token, so the newest `tokens` rows always cover what can fit.
        guard isOpen, let rows = try? await store.turnsAfterLastReset(limit: max(1, tokens)) else { return [] }
        var window: [ConversationMessage] = []
        for row in rows { window.appendRestored(row) }
        let ratio = ContextBudget.charsPerToken(window)
        let counts = window.map { m in m.tokens ?? max(1, ContextBudget.estimate(m.rawText ?? m.text, charsPerToken: ratio)) }
        let start = HistoryWindow.start(roles: window.map { m -> ChatMessage.Role in
            switch m.role { case .user: return .user; case .assistant: return .assistant; case .tool: return .tool }
        }, tokens: counts, room: tokens)
        window.removeFirst(start)
        // The window never starts in the middle of an exchange.
        while let first = window.first, first.role != .user { window.removeFirst() }
        logger.info("[timeline] restored messages=\(window.count) rows=\(rows.count) tokens=\(tokens)")
        return window
    }

    // MARK: Saving

    /// Saves a user utterance; the returned row gives the message its id, date and `seq` (nil = not saved).
    @discardableResult
    func recordUser(_ text: String, image: Bool = false, at ts: Date = Date()) -> TimelineTurn? {
        record(.user, text: text, raw: nil, meta: TurnMeta(image: image ? true : nil), ts: ts)
    }

    /// Saves a reply: complete at the end of its generation, or the part generated so far when it was cut.
    @discardableResult
    func recordAssistant(_ text: String, raw: String?, meta: TurnMeta, at ts: Date = Date()) -> TimelineTurn? {
        record(.assistant, text: text, raw: raw == text ? nil : raw, meta: meta, ts: ts)
    }

    /// Saves the lines recalled for a user utterance on its row, so a restored window renders the same prompt.
    func attachRecall(_ block: String, to row: TimelineTurn) {
        guard isOpen else { return }
        ops.yield { try await $0.setRecall(seq: row.seq, block: block) }
    }

    /// Saves the topic rules put in front of a user utterance on its row (same carrier as the recalled lines).
    func attachRules(_ block: String, to row: TimelineTurn) {
        guard isOpen else { return }
        ops.yield { try await $0.setRules(seq: row.seq, block: block) }
    }

    /// Writes the token count of a saved row into its `meta` (after the row itself: the queue is in order).
    func recordTokens(seq: Int64, tokens: Int, tokenizer: String) {
        guard isOpen else { return }
        ops.yield { try await $0.setTokens(seq: seq, tokens: tokens, tokenizer: tokenizer) }
    }

    /// Saves one tool step: one row of role `tool` per result, in call order, each with its result text exactly as the
    /// tool returned it (after the loop's own handling). The rows come between the question and the reply.
    @discardableResult
    func recordToolStep(calls: [ToolCall], results: [ToolResult], prose: String, rawProse: String?, callText: String?, at ts: Date = Date()) -> [TimelineTurn?] {
        results.enumerated().map { i, r in
            var meta = r
            meta.text = nil
            // A result with no call of its id is kept (name only) and surfaced, never dropped quietly.
            let call = calls.first { $0.id == r.callID } ?? { toolStepMismatches += 1; logger.error("[timeline] tool result \(r.callID) has no call in its step"); return ToolCall(id: r.callID, name: r.name) }()
            let tool = ToolRowMeta(index: i, call: call, result: meta,
                                   prose: i == 0 ? prose : nil, rawProse: i == 0 ? rawProse : nil, callText: i == 0 ? callText : nil)
            return record(.tool, text: r.text ?? "", raw: nil, meta: TurnMeta(tool: tool), ts: ts)
        }
    }

    /// Reset chat: the live window starts after this row. One marker is enough for an already empty window.
    func recordReset() {
        guard lastRole != nil, lastRole != .reset else { return }
        record(.reset, text: "", raw: nil, meta: TurnMeta(), ts: Date())
    }

    @discardableResult
    private func record(_ role: TimelineTurn.Role, text: String, raw: String?, meta: TurnMeta, ts: Date) -> TimelineTurn? {
        guard isOpen else { return nil }
        #if DEBUG
        if debugSavingOff { return nil }
        #endif
        let turn = TimelineTurn(seq: nextSeq, id: UUID(), ts: ts, role: role, text: text, raw: raw, meta: meta)
        nextSeq += 1
        lastRole = role
        ops.yield { try await $0.append(turn) }
        return turn
    }

    #if DEBUG
    /// Harness: saves many past rows (and their vectors) in one transaction.
    func debugBulkSave(_ items: [(role: TimelineTurn.Role, text: String, ts: Date, vector: [Float]?)], model: String) async -> ClosedRange<Int64>? {
        guard isOpen, !items.isEmpty else { return nil }
        let first = nextSeq
        let rows = items.enumerated().map { i, item in
            (TimelineTurn(seq: first + Int64(i), id: UUID(), ts: item.ts, role: item.role, text: item.text, raw: nil, meta: TurnMeta()), item.vector)
        }
        nextSeq += Int64(rows.count)
        lastRole = items[items.count - 1].role
        ops.yield { store in
            try await store.transaction { s in
                for (turn, vector) in rows {
                    try s.insert(turn)
                    if let vector { try s.putVector(kind: "turn", ref: String(turn.seq), model: model, vector: vector, ts: turn.ts, seq: turn.seq) }
                }
            }
        }
        await flush()
        return first...(nextSeq - 1)
    }
    #endif

    /// Returns when every write queued so far has reached the store.
    func flush() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            ops.yield { _ in done.resume() }
        }
    }

    // MARK: Erase, stats

    /// Erase memory: empties the live window and deletes everything saved. Turns taken afterwards start a new
    /// timeline. The row numbering goes on from where it was, so a row saved while the erase is queued, or after an
    /// erase that failed, can never collide with one on disk.
    func erase() async {
        onErase?()
        guard isOpen else { return }
        lastRole = nil
        ops.yield { try await $0.erase() }
        // The topic phrases are rows of the search table too: erased with it, written again at once, their vectors in the next break.
        let phrases = topicPhrases()
        if !phrases.isEmpty {
            ops.yield { try await $0.syncTopicTexts(phrases) }
            NotificationCenter.default.post(name: .topicPhrasesChanged, object: nil)
        }
        await refreshStats()
        onErased?()
        if stats.turns > 0 { lastRole = (try? await store.lastTurns(limit: 1))?.last?.role }
    }

    func refreshStats() async {
        await flush()
        stats = await store.stats()
    }
}
