import Foundation

/// Where `search_memory` gets its inputs (context plan 4.11). Every dependency of the tool on another part of the app is
/// in this one function; the tool itself (`MemoryTool`) knows none of them.
extension VoicePipeline {
    func memoryToolSources() -> MemoryTool.Sources {
        MemoryTool.Sources(
            // 4.9 over the whole timeline outside the live window. The memory block's entries and their spans (4.9) join
            // the excluded ranges when the memory block exists (C04).
            search: { [weak self] query, from, to, limit in
                guard let self, let (store, excluded) = await self.searchTarget() else { throw MemorySearchError.timelineUnavailable }
                let out = await TimelineSearch(store: store, embedder: MemoryEmbedder.shared)
                    .search(query, from: from, to: to, limit: limit ?? Int.max, excluding: excluded)
                if let failure = out.error { throw MemorySearchError.failed(failure) }
                return out.hits
            },
            // T03 (waits for it): the per-branch score gate of 4.10 (`MemoryHit.cosine` and `MemoryHit.textScore` against the measured thresholds).
            passesGate: { _ in true },
            // 4.1: the cells left in the window of the path that answers (the local context, or the remote window), `ContextBudget.free`.
            freeCells: { [weak self] in
                guard let self else { return nil }
                return await self.llmManager.budgetReport().budget.free
            },
            // Wait for T03 (the "Longest wait for memory" setting) and C01 (the model's measured read speed).
            readSpeed: { nil },
            longestWait: { nil },
            // The loaded model's tokenizer; with none loaded (a remote-only setup) the byte count, which is never below the real count for English.
            tokens: { [weak self] text in
                await MainActor.run { self?.llmManager.local.context?.tokenCountNow(text) } ?? (text.utf8.count + 2) / 3
            })
    }
}

extension VoicePipeline {
    /// The store to search and the rows to leave out; nil when the saved conversation is not open.
    @MainActor fileprivate func searchTarget() -> (TimelineStore, [ClosedRange<Int64>])? {
        guard let timeline, timeline.isOpen else { return nil }
        return (timeline.store, liveWindowRows)
    }
}
