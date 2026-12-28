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
            // 4.1: the cells left in the window of the path that answers (the local context, or the remote window), as recall reads them.
            freeCells: { [weak self] in
                guard let self else { return nil }
                return await self.llmManager.recallBudget(conversation: self.conversationHistory.chatMessages).free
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
            },
            // The step of this call: the pass after its result starts its window where this pass did and reads only the step.
            stepCells: { [weak self] in await self?.runningStepCells() ?? (0, 1) })
    }

    func runningStepCells() -> (cells: Int, calls: Int)? {
        guard let step = runningToolStep else { return nil }
        let cells = llmManager.toolStepCells(calls: step.calls, callText: llmManager.lastToolCallText, prose: step.prose)
        logger.info("[tool] step cells=\(cells) calls=\(step.calls.count)")
        return (cells, step.calls.count)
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
