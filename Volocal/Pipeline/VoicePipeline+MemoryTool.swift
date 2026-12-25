import Foundation

/// Where `search_memory` gets its inputs (context plan 4.11). Every dependency of the tool on another part of the app is
/// in this one function; the tool itself (`MemoryTool`) knows none of them.
extension VoicePipeline {
    func memoryToolSources() -> MemoryTool.Sources {
        MemoryTool.Sources(
            // 4.9 over the whole timeline outside the live window. The memory block's entries and their spans (4.9) join
            // the excluded ranges when the memory block exists (C04).
            search: { [weak self] query, from, to, limit in
                guard let self else { return [] }
                guard let store = await self.timeline?.store else { return [] }
                let excluded = await self.liveWindowRows
                return await TimelineSearch(store: store, embedder: MemoryEmbedder.shared)
                    .search(query, from: from, to: to, limit: limit ?? Int.max, excluding: excluded).hits
            },
            // T03: the per-branch score gate of 4.10 (`MemoryHit.cosine`, `MemoryHit.textScore`). Until T03 is integrated every ranked hit passes.
            passesGate: { _ in true },
            // C03: `ContextBudget.free`, the cells left in the window after the history in use.
            freeCells: { nil },
            // C01 / T03: the loaded model's measured read speed, and the Memory tab's "Longest wait for memory".
            readSpeed: { nil },
            longestWait: { nil },
            // The loaded model's tokenizer; with none loaded (a remote-only setup) the byte count, which is never below the real count for English.
            tokens: { [weak self] text in
                await MainActor.run { self?.llmManager.local.context?.tokenCountNow(text) } ?? (text.utf8.count + 2) / 3
            })
    }
}
