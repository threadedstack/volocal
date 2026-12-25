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
                    "saveError": sheet.saveError ?? NSNull()] as [String: Any]
        }

        // rules_state {op?: add|update|delete|enable|disable|up|down|reorder|clear, id|target (uuid or 1-based position), text, enabled,
        //              order: [uuid]}: the rules, the always-rules block the prompts carry (local persona side and the composed system
        //              prompt the remote path sends), and the budget terms (`rul`, `sys`, `H`).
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
                    _ = try store.add(text: text, enabled: (args["enabled"] as? Bool) ?? true)
                case "update":
                    _ = try store.update(id: try target().id, text: args["text"] as? String, enabled: args["enabled"] as? Bool)
                case "delete": try store.delete(id: try target().id)
                case "enable": _ = try store.update(id: try target().id, enabled: true)
                case "disable": _ = try store.update(id: try target().id, enabled: false)
                case "up": try store.move(id: try target().id, by: -1)
                case "down": try store.move(id: try target().id, by: 1)
                case "reorder":
                    guard let order = args["order"] as? [String] else { throw HarnessError("missing order") }
                    try store.reorder(ids: try order.map { try store.resolve($0).id })
                case "clear": for r in store.rules { try store.delete(id: r.id) }
                case .some(let op): throw HarnessError("unknown op \(op)")
                }
            } catch let e as RuleError {
                return ["ok": false, "error": e.code, "message": e.description, "count": store.rules.count] as [String: Any]
            }
            let llm = pipeline.llmManager
            var out = store.stateJSON()
            out["ok"] = true
            out["localPersonaSide"] = llm.local.personaSide
            out["systemPrompt"] = llm.systemPrompt
            out["budget"] = (await llm.budgetReport()).json
            return out
        }
    }
}
#endif
