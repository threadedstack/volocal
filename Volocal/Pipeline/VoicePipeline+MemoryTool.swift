import Foundation

private let logger = VLog.logger("pipeline")

/// Where `search_memory` gets its inputs (context plan 4.11). Every dependency of the tool on another part of the app is
/// in this one function; the tool itself (`MemoryTool`) knows none of them.
extension VoicePipeline {
    func memoryToolSources() -> MemoryTool.Sources {
        MemoryTool.Sources(
            // 4.9 over the whole timeline outside what the prompt already shows. No time limit of its own: a barge-in or the end of the turn
            // cancels the call, and that reaches the scan's own cancellation checks.
            search: { [weak self] query, from, to, limit in
                guard let self else { throw MemorySearchError.timelineUnavailable }
                return try await self.memoryToolSearch(query, from: from, to: to, limit: limit)
            },
            // 4.1: the cells left in the window of the path that answers (the local context, or the remote window), as recall reads them, less what the
            // step of this call takes around the result in the next pass (the call and the framing of both entries): the pass after the result then
            // starts its window where this pass did and reads only the step.
            freeCells: { [weak self] in
                guard let self else { return nil }
                return await self.freeCellsForResult()
            },
            // The measured read speed of the model that answers, and the one wait recall uses (the user's setting, else the median first-word delay).
            readSpeed: { [weak self] in await self?.recallMeasurements().speed.tokensPerSecond },
            longestWait: { [weak self] in
                guard let self else { return nil }
                return await RecallCeiling.wait(user: self.recallWaitSetting(), median: self.recallMeasurements().delays.median)
            },
            // The loaded model's tokenizer; with none loaded (a remote-only setup) the count recall uses.
            tokens: { [weak self] text in
                await MainActor.run { self?.llmManager.local.context?.tokenCountNow(text) } ?? RecallBlock.estimatedTokens(text)
            })
    }

    /// The cells a result may take: the free cells less the step's own cells (the call and the framing of its entries), shared by the calls of
    /// the step. When the free cells are not even the step's, the free cells are all there is to bound by: the window then moves in the next pass.
    func freeCellsForResult() async -> Int {
        let free = await llmManager.recallBudget(conversation: conversationHistory.chatMessages).free
        guard let step = runningToolStep else { return free }
        let cells = llmManager.toolStepCells(calls: step.calls, callText: llmManager.lastToolCallText, prose: step.prose)
        logger.info("[tool] result room free=\(free) step=\(cells) calls=\(step.calls.count)")
        return free > cells ? (free - cells) / step.calls.count : free
    }

    /// With the model's `limit`: that many of the best-ranked rows. Without one: the rows that pass the recall gate (the gap rule and the
    /// term-kind rule), computed inside the days asked for; when the gate passes nothing, the rows that hold the words of the query answer. When the embedding call throws the gate does not exist (4.10), so the full-text
    /// ranking answers ungated, as plan 4.9 says.
    func memoryToolSearch(_ query: String, from: Date?, to: Date?, limit: Int?) async throws -> [MemoryHit] {
        guard let timeline, timeline.isOpen else { throw MemorySearchError.timelineUnavailable }
        let search = TimelineSearch(store: timeline.store, embedder: recallEmbedder)
        // Only the rows the request carries verbatim: a note in the memory block is a summary, the search returns the dated raw lines, so a row a note covers is not a duplicate.
        let excluded = await verbatimRowsOfNextRequest()
        var mode = TimelineSearch.Mode.hybrid
        if limit == nil {
            let out = await search.recall(query, calibration: recallCalibration, from: from, to: to, excluding: excluded)
            try Task.checkCancellation()
            if out.skipped == nil {
                if !out.hits.isEmpty { return out.hits }
                mode = .text   // a gate that passes nothing leaves the rows that hold the words of the query
            }
        }
        let out = await search.search(query, from: from, to: to, limit: limit ?? Int.max, excluding: excluded, mode: mode)
        try Task.checkCancellation()
        if let error = out.error { throw MemorySearchError.failed(error) }
        return out.hits
    }
}
