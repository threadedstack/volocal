#if DEBUG
import Foundation

/// D04 harness: `import_model {path, verify?}` (a file already in the container, e.g. pushed with `devicectl device copy to`;
/// same code path as the Files picker), `delete_model {id}`, `models_state {meta?}` (records, storage usage). `list_models`
/// also returns the records under `local`.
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

        h.register("models_state") { args in
            store.refresh()
            if (args["meta"] as? Bool) == true { await store.fillMetadata() }
            return store.json
        }
    }
}
#endif
