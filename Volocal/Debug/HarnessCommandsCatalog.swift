#if DEBUG
import Foundation

/// D01 harness: `list_models {"catalog":true}` (tier, RAM, recommended entries with fit) and the `device` state key.
@MainActor
enum HarnessCommandsCatalog {
    static func install() {
        let h = Harness.shared
        h.registerState("device") { DeviceTierClassifier.current().json }
        h.register("list_models") { args in
            let profile = DeviceTierClassifier.current()
            var out = profile.json
            let store = LocalModelStore.shared
            store.refresh()
            if (args["meta"] as? Bool) == true { await store.fillMetadata() }
            out["local"] = store.json
            out["active"] = ModelSelector.shared.host?.activeModelFile ?? NSNull()
            out["activeModelID"] = SettingsStore.shared.activeModelID
            out["selector"] = ModelSelector.shared.json
            guard (args["catalog"] as? Bool) == true else { return out }
            let wantRefresh = (args["refresh"] as? Bool) ?? SettingsStore.shared.catalogRefresh
            let catalog = await ModelCatalog.resolve(refreshEnabled: wantRefresh, tier: profile.tier)
            let ceiling = MemoryBudget.ceiling()
            func row(_ e: CatalogEntry, _ fit: CatalogFit) -> [String: Any] {
                ["id": e.id, "displayName": e.displayName, "quant": e.quant, "sizeBytes": e.sizeBytes, "sha256": e.sha256 ?? "",
                 "minRamGB": e.minRamGB, "thinking": e.thinking, "template": e.chatTemplateHint, "url": e.downloadURL.absoluteString,
                 "tags": e.tags, "fit": fit.json]
            }
            out["refreshed"] = wantRefresh
            out["ceilingBytes"] = ceiling
            out["defaultID"] = catalog.defaultID
            out["entries"] = catalog.entries.map { row($0, ModelCatalog.fit($0, ceilingBytes: ceiling)) }
            out["recommended"] = catalog.recommended(tier: profile.tier, ceilingBytes: ceiling).map { row($0.entry, $0.fit) }
            return out
        }
    }
}
#endif
