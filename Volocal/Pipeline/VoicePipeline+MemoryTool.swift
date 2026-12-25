import Foundation

/// Where `search_memory` gets its inputs (context plan 4.11). Every dependency of the tool on another part of the app is
/// in this one function; the tool itself (`MemoryTool`) knows none of them.
extension VoicePipeline {
    func memoryToolSources() -> MemoryTool.Sources {
        MemoryTool.Sources(
            // 4.9 over the whole timeline outside what the prompt already shows, the whole search under the one wait of memory reads.
            search: { [weak self] query, from, to, limit in
                guard let self else { throw MemorySearchError.timelineUnavailable }
                var failure: MemorySearchError?
                let hits = await self.withinWait { await self.memoryToolSearch(query, from: from, to: to, limit: limit, failure: &failure) }
                if let failure { throw failure }
                guard let hits else {
                    if Task.isCancelled { throw CancellationError() }
                    throw MemorySearchError.waitPassed
                }
                return hits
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
            // The loaded model's tokenizer; with none loaded (a remote-only setup) the byte count, which is never below the real count for English.
            tokens: { [weak self] text in
                await MainActor.run { self?.llmManager.local.context?.tokenCountNow(text) } ?? (text.utf8.count + 2) / 3
            })
    }

    /// With the model's `limit`: that many of the best-ranked rows. Without one: the rows that pass the recall gate (the gap rule and the
    /// term-kind rule); the date arguments narrow the passing rows. Without the embedding model the gate does not exist (4.10), so the
    /// full-text ranking answers alone, as 4.9 says.
    private func memoryToolSearch(_ query: String, from: Date?, to: Date?, limit: Int?, failure: inout MemorySearchError?) async -> [MemoryHit] {
        guard let timeline, timeline.isOpen else { failure = .timelineUnavailable; return [] }
        let search = TimelineSearch(store: timeline.store, embedder: recallEmbedder)
        let excluded = searchExclusions
        if limit == nil {
            let out = await search.recall(query, calibration: recallCalibration, excluding: excluded)
            if out.skipped == nil { return Self.within(out.hits, from: from, to: to) }
            if out.skipped == "cancelled" { return [] }
        }
        let out = await search.search(query, from: from, to: to, limit: limit ?? Int.max, excluding: excluded)
        if let error = out.error { failure = .failed(error) }
        return out.hits
    }

    /// The hits whose row lies within the days asked for.
    nonisolated static func within(_ hits: [MemoryHit], from: Date?, to: Date?) -> [MemoryHit] {
        hits.filter { h in (from.map { h.turn.ts >= $0 } ?? true) && (to.map { h.turn.ts <= $0 } ?? true) }
    }
}
