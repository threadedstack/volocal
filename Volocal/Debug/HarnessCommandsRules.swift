#if DEBUG
import Foundation

/// R01a harness: `rules_state` reads the rules, what the prompt carries of them and the budget's `rul`; with `op` it also changes them
/// through the same store the Rules tab uses. The `rules` state section and `rulesUI` (the tab's navigation) ride in `state`.
@MainActor
enum HarnessCommandsRules {
    static func install(pipeline: VoicePipeline) {
        let h = Harness.shared
        RuleStore.shared.llm = pipeline.llmManager

        h.registerState("rules") { RuleStore.shared.stateJSON() }
        h.registerState("rulesUI") {
            let sheet = RuleSheetState.shared
            var route: Any = NSNull()
            switch sheet.route { case .new?: route = "new"; case .edit(let id)?: route = id.uuidString; case nil: break }
            return ["presented": SettingsSheetState.shared.isPresented && SettingsSheetState.shared.tab == .rules, "route": route,
                    "saveError": sheet.saveError ?? NSNull(),
                    // The rows the tab marks "Not in use" (`rule.notInUse.<id>`): the same `isInUse` the list view reads.
                    "notInUse": RuleStore.shared.rules.filter { $0.enabled && !RuleStore.shared.isInUse($0.id) }.map { $0.id.uuidString }] as [String: Any]
        }

        // fill_window {filler?}: appends plain exchanges without the model until no kept message carries a topic-rules block; reports the window limits
        // in force (`historyRoom`), the window start, how many exchanges it took and the bound derived from them.
        h.register("fill_window") { args in
            await pipeline.debugFillWindow(filler: (args["filler"] as? String) ?? "Plain filler talk about nothing in particular.")
        }

        // rules_state {op?: add (id? keeps a rule's identity when it is put back; topic? ties it to a topic phrase)|enable|disable|clear, target (uuid or 1-based position), text, enabled, topic}: the rules, the always-rules block the prompts carry (all that are on, before the fit), which of them
        //              the local and the remote prompt carry, and the budget terms (`rul`, `sys`, `H`).
        h.register("rules_state") { args in
            let store = RuleStore.shared
            @MainActor func target() throws -> Rule {
                guard let k = (args["id"] as? String) ?? (args["target"] as? String) ?? (args["target"] as? Int).map(String.init) else { throw HarnessError("missing id|target") }
                return try store.resolve(k)
            }
            do {
                switch args["op"] as? String {
                case nil: break
                case "add":
                    guard let text = args["text"] as? String else { throw HarnessError("missing text") }
                    _ = try store.add(text: text, enabled: (args["enabled"] as? Bool) ?? true, id: (args["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID(), topic: args["topic"] as? String, memory: (args["memory"] as? Bool) ?? false)
                case "enable": _ = try store.update(id: try target().id, enabled: true)
                case "disable": _ = try store.update(id: try target().id, enabled: false)
                case "clear": for r in store.rules { try store.delete(id: r.id) }
                case .some(let op): throw HarnessError("unknown op \(op)")
                }
            } catch let e as RuleError {
                return ["ok": false, "error": e.code, "message": e.description, "count": store.rules.count] as [String: Any]
            }
            let llm = pipeline.llmManager
            var out = store.stateJSON()
            out["ok"] = true
            out["topicBlocksInWindow"] = await pipeline.topicBlocksInWindow()
            out["topicHeader"] = RulesBlock.topicHeader
            out["localPersonaSide"] = llm.local.personaSide
            out["systemPrompt"] = llm.systemPrompt
            let report = await llm.budgetReport()
            out["budget"] = report.json
            // Which rules are in the prompt: the first `rulesUsed` of those that are on (whole, in list order); the rest do not fit.
            let rows = (try? await TimelineRecorder.shared.store.topicTexts()) ?? [:]
            out["topicIndex"] = ["texts": rows, "vectors": ((try? await TimelineRecorder.shared.store.topicVectorRefs(model: EmbedderModel.modelID)) ?? []).sorted()] as [String: Any]
            out["rulesInPrompt"] = Array(store.alwaysTexts.prefix(report.budget.rulesUsed))
            out["rulesLeftOut"] = Array(store.alwaysTexts.dropFirst(report.budget.rulesUsed))
            out["memoryRulesLeftOut"] = store.stateJSON()["memoryRulesLeftOut"] ?? []
            out["remoteRulesInPrompt"] = Array(store.alwaysTexts.prefix(llm.remoteRuleCount()))
            return out
        }
    }
}
#endif
