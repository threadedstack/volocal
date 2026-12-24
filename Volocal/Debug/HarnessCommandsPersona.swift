#if DEBUG
import Foundation

private let logger = VLog.logger("harness")

/// P01 harness commands: `persona_crud`, `set_persona`, and the `persona` state section.
@MainActor
enum HarnessCommandsPersona {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        let store = PersonaStore.shared
        store.llm = pipeline.llmManager

        h.registerState("persona") { PersonaStore.shared.stateJSON() }
        h.registerState("personaUI") {
            let sheet = PersonaSheetState.shared
            return ["presented": SettingsSheetState.shared.isPresented && SettingsSheetState.shared.tab == .persona, "editing": sheet.editing?.uuidString ?? NSNull(),
                    "saveError": sheet.saveError ?? NSNull(), "lastSaved": sheet.lastSaved ?? NSNull()] as [String: Any]
        }

        // persona_crud{op: list|get|create|update|duplicate|delete|reset|select, id|target, name, prompt,
        //              defaultModelID (null clears), samplingOverrides ({} or null clears)}
        h.register("persona_crud") { args in
            let store = PersonaStore.shared
            guard let op = args["op"] as? String else { throw HarnessError("missing op") }
            @MainActor func target() throws -> Persona {
                guard let k = (args["id"] as? String) ?? (args["target"] as? String) else { throw HarnessError("missing id|target") }
                return try store.resolve(k)
            }
            func overrides() throws -> SamplingOverrides?? {
                guard args.keys.contains("samplingOverrides") else { return .none }
                guard let o = args["samplingOverrides"] as? [String: Any] else { return .some(nil) }
                do { return .some(try SamplingOverrides(json: o)) } catch { throw PersonaError.invalidOverrides("\(error)") }
            }
            func model() -> String?? {
                guard args.keys.contains("defaultModelID") else { return .none }
                return .some(args["defaultModelID"] as? String)
            }
            do {
                switch op {
                case "list": break
                case "get": return try target().json
                case "create":
                    guard let name = args["name"] as? String else { throw HarnessError("missing name") }
                    let o = try overrides()
                    let p = try await store.create(name: name, prompt: (args["prompt"] as? String) ?? "",
                                                   defaultModelID: args["defaultModelID"] as? String, samplingOverrides: o ?? nil)
                    return ["ok": true, "persona": p.json, "count": store.personas.count] as [String: Any]
                case "update":
                    let t = try target()
                    let p = try await store.update(id: t.id, name: args["name"] as? String, prompt: args["prompt"] as? String,
                                                   defaultModelID: model(), samplingOverrides: try overrides())
                    return ["ok": true, "persona": p.json] as [String: Any]
                case "duplicate":
                    let p = try await store.duplicate(id: try target().id)
                    return ["ok": true, "persona": p.json, "count": store.personas.count] as [String: Any]
                case "delete":
                    try await store.delete(id: try target().id)
                    return ["ok": true, "count": store.personas.count, "active": store.activePersona.name] as [String: Any]
                case "reset":
                    let p = try await store.resetBuiltIn(id: try target().id)
                    return ["ok": true, "persona": p.json, "text": p.systemPrompt] as [String: Any]
                case "select":
                    let r = try await store.select(id: try target().id)
                    return ["ok": true, "apply": r.json, "active": store.activePersona.name] as [String: Any]
                default: throw HarnessError("unknown op \(op)")
                }
            } catch let e as PersonaError {
                return ["ok": false, "error": e.code, "message": e.description, "count": store.personas.count] as [String: Any]
            }
            return ["ok": true, "count": store.personas.count, "active": store.activePersona.name,
                    "personas": store.personas.map(\.json)] as [String: Any]
        }

        // persona_reset: a clean precondition. Deletes every non-built-in persona, restores the built-ins' shipped
        // prompts, selects Default and waits for that apply (model/sampling revert) to finish.
        h.register("persona_reset") { _ in
            let store = PersonaStore.shared
            for p in store.personas where !p.isBuiltIn { try await store.delete(id: p.id) }
            for p in store.personas where p.isBuiltIn { _ = try await store.resetBuiltIn(id: p.id) }
            let r = try await store.select(id: Persona.defaultID)
            while store.applyPending { try await Task.sleep(for: .milliseconds(100)) }
            return ["ok": true, "count": store.personas.count, "active": store.activePersona.name, "apply": r.json] as [String: Any]
        }

        // model_fit{id, fileBytes?}: catalog resolution + memory-fit verdict (no load).
        h.register("model_fit") { args in
            guard let key = args["id"] as? String else { throw HarnessError("missing id") }
            let r = ModelResolver.resolve(key)
            let llm = pipeline.llmManager
            var res = r
            var bytes = r.fileBytes
            if let b = (args["fileBytes"] as? NSNumber)?.uint64Value { bytes = b; res = ModelResolution(id: r.id, entry: CatalogEntry(model: r.id, displayName: r.id, quant: "", hfRepo: "x/x", hfFilename: r.id, params: 0, sizeBytes: Int64(b), sha256: nil, minRamGB: 0, thinking: false, chatTemplateHint: "", recommendedSampling: nil, tags: []), path: nil) }
            let v = ModelFit.classify(res, residentLLMBytes: llm.local.modelSizeBytes)
            let p = (SettingsStore.shared.contextParams(forModelID: ((res.path ?? res.id) as NSString).lastPathComponent) ?? ContextInitParams()).normalized()
            let nCtx = ModelFit.contextPlan(res, params: p, residentLLMBytes: llm.local.modelSizeBytes).effective
            return ["id": r.id, "catalogID": r.entry?.model ?? NSNull(), "onDisk": r.path != nil, "fileMB": MemoryBudget.mb(bytes), "nCtx": nCtx,
                    "fit": v.fit.rawValue, "needMB": v.needMB, "headroomMB": v.headroomMB,
                    "loadState": llm.loadState.label] as [String: Any]
        }

        // open_persona{edit?: id|name} / close_persona: the Settings drawer's Persona tab (list, or straight into the editor).
        h.register("open_persona") { args in
            let sheet = PersonaSheetState.shared
            sheet.editing = nil
            if let k = args["edit"] as? String { sheet.editing = try PersonaStore.shared.resolve(k).id }
            SettingsSheetState.shared.open(.persona)
            try? await Task.sleep(nanoseconds: 800_000_000)
            return ["ok": true, "presented": SettingsSheetState.shared.isPresented, "tab": SettingsSheetState.shared.tab.rawValue,
                    "editing": sheet.editing?.uuidString ?? NSNull()] as [String: Any]
        }
        h.register("close_persona") { _ in
            SettingsSheetState.shared.close()
            PersonaSheetState.shared.editing = nil
            return ["ok": true] as [String: Any]
        }

        // set_persona{id|name}: select + apply (prompt, sampling overrides, default model).
        h.register("set_persona") { args in
            let store = PersonaStore.shared
            guard let k = (args["id"] as? String) ?? (args["name"] as? String) else { throw HarnessError("missing id|name") }
            do {
                let p = try store.resolve(k)
                let r = try await store.select(id: p.id)
                let llm = pipeline.llmManager
                return ["ok": true, "active": store.activePersona.name, "apply": r.json,
                        "endsWithInstruction": llm.systemPrompt.hasSuffix(llm.composed.instruction),
                        "sampling": llm.local.sampling.json, "loadedModel": llm.loadedModelID ?? NSNull()] as [String: Any]
            } catch let e as PersonaError {
                return ["ok": false, "error": e.code, "message": e.description] as [String: Any]
            }
        }
    }
}
#endif
