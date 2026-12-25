import SwiftUI

/// The rule editor: the text, the on/off switch, and the rule's measured size with whether it fits the free cells of the loaded
/// model. A new rule (`ruleID` nil) is added by Save; Delete removes a saved one. Nothing limits the length: the budget does.
struct RuleEditorView: View {
    let ruleID: UUID?
    @ObservedObject private var store: RuleStore
    @ObservedObject private var sheet = RuleSheetState.shared
    @State private var text = ""
    @State private var enabled = true
    @State private var loaded = false
    @State private var saved = false
    @State private var sizeLine = ""

    init(ruleID: UUID?, store: RuleStore = .shared) {
        self.ruleID = ruleID
        self.store = store
    }

    var body: some View {
        Form {
            if let e = sheet.saveError {
                Section { Text(e).foregroundStyle(.red).accessibilityIdentifier("rule.saveError") }
            }
            Section {
                Button("Save") { save() }.harnessControl(id: "rule.save") { save() }
                if ruleID != nil {
                    Button("Delete", role: .destructive) { delete() }.harnessControl(id: "rule.delete") { delete() }
                }
                if saved { Text("Saved").foregroundStyle(.secondary).accessibilityIdentifier("rule.saved") }
            }
            Section {
                Toggle("On", isOn: $enabled).harnessControl(id: "rule.enabled") { enabled.toggle() }
            }
            Section {
                TextEditor(text: $text).frame(minHeight: 160).harnessControl(id: "rule.text", text: $text)
                Text(sizeLine).font(.caption.monospacedDigit()).foregroundStyle(.secondary).accessibilityIdentifier("rule.size")
            } header: { Text("Rule") }
              footer: { Text("The model follows this in every reply. It is sent to the remote server when one is set up.") }
        }
        .navigationTitle(ruleID == nil ? "New rule" : "Rule")
        .task { load() }
        .onChange(of: text) { _, _ in saved = false }
        .onChange(of: enabled) { _, _ in saved = false }
        .task(id: text) { await measure() }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        sheet.saveError = nil
        if let id = ruleID, let r = store.rule(id: id) { text = r.text; enabled = r.enabled }
    }

    private func measure() async {
        let probe = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !probe.isEmpty else { sizeLine = "0 tokens"; return }
        if let f = await store.fit(text: text, savedID: ruleID) {
            if !f.inPrompt { sizeLine = "\(f.tokens) tokens, not in use: it does not fit the window next to the persona floor, the mood instruction, the tools and the reply setting" }
            else { sizeLine = f.fits ? "\(f.tokens) tokens, fits (\(f.free) cells free)" : "\(f.tokens) tokens, in use, but the history has no free cells left (\(f.free))" }
        } else {
            sizeLine = "\(store.tokens(of: text)) tokens"
        }
    }

    private func save() {
        do {
            if let id = ruleID { _ = try store.update(id: id, text: text, enabled: enabled); saved = true } else {
                _ = try store.add(text: text, enabled: enabled)
                sheet.route = nil
            }
            sheet.saveError = nil
        } catch { sheet.saveError = "\(error)" }
    }

    private func delete() {
        guard let id = ruleID else { return }
        do { try store.delete(id: id); sheet.route = nil; sheet.saveError = nil } catch { sheet.saveError = "\(error)" }
    }
}
