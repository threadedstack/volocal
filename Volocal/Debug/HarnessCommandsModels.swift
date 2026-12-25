#if DEBUG
import Foundation

/// D04 harness: `import_model {path, verify?}` (a file already in the container, e.g. pushed with `devicectl device copy to`;
/// same code path as the Files picker), `delete_model {id}`, `models_state {meta?}` (records, storage usage). `list_models`
/// also returns the records under `local`. D06: `select_model {id}` (hot swap, last one wins, `{error:"wontFit"}` when rejected),
/// `kill_app_mid_load {id?, afterMs?}` (SIGKILL while a load is in flight, for the crash-loop test), state `model`.
@MainActor
enum HarnessCommandsModels {
    /// Absolute, or relative to the app container (`Documents/incoming/x.gguf`, as `devicectl copy to` addresses it).
    static func sourceURL(_ path: String) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.deletingLastPathComponent().appendingPathComponent(path)
    }

    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let store = LocalModelStore.shared
        store.host = pipeline.llmManager
        h.registerState("localModels") { store.json }

        h.register("import_model") { args in
            guard let path = args["path"] as? String else { throw HarnessError("import_model needs path") }
            let t0 = FileLogSink.monotonicMs()
            let r = try await store.importModel(from: sourceURL(path), verifySHA256: args["verify"] as? String)
            var o = r.json; o["ms"] = FileLogSink.monotonicMs() - t0
            return o
        }

        h.register("delete_model") { args in
            guard let id = args["id"] as? String else { throw HarnessError("delete_model needs id") }
            let o = try await store.delete(id: id)
            return ["id": o.id, "freedBytes": o.freedBytes, "wasActive": o.wasActive, "fellBackTo": o.fellBackTo ?? NSNull(),
                    "activeAfter": pipeline.llmManager.effectiveModelID ?? NSNull(), "totalBytes": store.totalBytes] as [String: Any]
        }

        let selector = ModelSelector.shared
        selector.follow(pipeline.llmManager)
        h.registerState("model") {
            var o = selector.json
            o["activeModelID"] = SettingsStore.shared.activeModelID
            o["lastGoodModelID"] = SettingsStore.shared.lastGoodModelID
            o["sentinel"] = ModelSentinel.shared.snapshot
            o["settingsSentinel"] = SettingsStore.shared.loadingModelSentinel.map { ["modelID": $0.modelID, "staleLaunches": $0.staleLaunches] } ?? [:] as [String: Any]
            o["residentCount"] = LlamaContext.liveContexts
            o["peakResidentCount"] = LlamaContext.peakLiveContexts
            return o
        }

        h.register("select_model") { args in
            if args["sequence"] == nil, (args["id"] as? String)?.isEmpty != false { throw HarnessError("select_model needs id or sequence") }
            let id = (args["id"] as? String) ?? ""
            // `dryRun:true` returns the memory-gate verdict for the model at its configured n_ctx and loads nothing.
            if (args["dryRun"] as? Bool) == true { return selector.gate(id) }
            // `sequence:[a,b,...]` + `gapMs`: fires the selects back to back in-process (last one wins) and returns every outcome.
            if let seq = args["sequence"] as? [String], !seq.isEmpty {
                let gap = (args["gapMs"] as? Int) ?? 50
                var tasks: [Task<SelectOutcome, Never>] = []
                for (i, key) in seq.enumerated() {
                    tasks.append(Task { @MainActor in await selector.select(key) })
                    if i < seq.count - 1 { try await Task.sleep(for: .milliseconds(gap)) }
                }
                var outs: [[String: Any]] = []
                for t in tasks { outs.append(await t.value.json) }
                return ["outcomes": outs, "loaded": pipeline.llmManager.loadedModelID ?? "", "loadState": pipeline.llmManager.loadState.label,
                        "peakResidentCount": LlamaContext.peakLiveContexts, "supersededCount": selector.supersededCount] as [String: Any]
            }
            // `wait:false` returns once the request is queued, so a second select can be fired while the first loads.
            if (args["wait"] as? Bool) == false {
                Task { @MainActor in _ = await selector.select(id) }
                return ["queued": true, "id": id] as [String: Any]
            }
            var o = (await selector.select(id, force: (args["force"] as? Bool) ?? false)).json
            o["loadState"] = pipeline.llmManager.loadState.label
            o["loaded"] = pipeline.llmManager.loadedModelID ?? ""
            o["residentCount"] = LlamaContext.liveContexts
            o["peakResidentCount"] = LlamaContext.peakLiveContexts
            return o
        }

        h.register("retry_model") { _ in
            if !pipeline.isReady { await pipeline.retryLLMLoad(); return ["retried": "boot", "ready": pipeline.isReady] as [String: Any] }
            guard let o = await selector.retry() else { return ["retried": false] as [String: Any] }
            return o.json
        }

        // Crash-loop test (R3-24): start loading `id` (default: the loaded model, reloaded), and SIGKILL this process
        // `afterMs` after the load began. The reply is sent first; the kill follows on a detached timer.
        h.register("kill_app_mid_load") { args in
            let afterMs = (args["afterMs"] as? Int) ?? 400
            let key = (args["id"] as? String) ?? pipeline.llmManager.loadedModelID ?? ModelRegistry.llmFilename
            Task { @MainActor in _ = await selector.select(key, force: true) }
            // The clock starts when the llama `loading` sentinel is flushed, so the kill always lands inside the weight load.
            Task.detached {
                for _ in 0..<300 where ModelSentinel.shared.pending?.op != "loading" { try? await Task.sleep(for: .milliseconds(50)) }
                try? await Task.sleep(for: .milliseconds(afterMs))
                kill(getpid(), SIGKILL)
            }
            return ["scheduled": true, "id": key, "afterMs": afterMs] as [String: Any]
        }

        h.register("models_state") { args in
            store.refresh()
            if (args["meta"] as? Bool) == true { await store.fillMetadata() }
            return store.json
        }
    }
}
#endif
