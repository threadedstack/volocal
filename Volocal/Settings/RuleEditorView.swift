import SwiftUI

/// The rule editor: the text, the on/off switch, and the rule's measured size with whether it fits the free cells of the loaded
/// model. A new rule (`ruleID` nil) is added by Save; Delete removes a saved one. Nothing limits the length: the budget does.
struct RuleEditorView: View {
    let ruleID: UUID?
    @ObservedObject private var store: RuleStore
    @ObservedObject private var sheet = RuleSheetState.shared
    @State private var text: String
    @State private var enabled: Bool
    @State private var topic: String
    @State private var saved = false
    @State private var sizeLine = ""

    init(ruleID: UUID?, store: RuleStore = .shared) {
        self.ruleID = ruleID
        self.store = store
        // The fields start as the saved rule, so a text set at once (the harness) is never overwritten by a later load.
        let saved = ruleID.flatMap { store.rule(id: $0) }
        _text = State(initialValue: saved?.text ?? "")
        _enabled = State(initialValue: saved?.enabled ?? true)
        _topic = State(initialValue: saved?.topic ?? "")
    }

    var body: some View {
        Form {
            if let e = sheet.saveError {
                Section { Text(e).foregroundStyle(.red).accessibilityIdentifier("rule.saveError") }
            }
            Section {
                Toggle("On", isOn: $enabled).harnessControl(id: "rule.enabled") { enabled.toggle() }
            }
            Section {
                TextEditor(text: $text).frame(minHeight: 160).harnessControl(id: "rule.text", text: $text)
                Text(sizeLine).font(.caption.monospacedDigit()).foregroundStyle(.secondary).accessibilityIdentifier("rule.size")
                if saved { Text("Saved").foregroundStyle(.secondary).accessibilityIdentifier("rule.saved") }
            } header: { Text("Rule") }
              footer: { Text("The model follows this in every reply. It is sent to the remote server when one is set up.") }
            Section {
                TextField("Topic (empty: every reply)", text: $topic).harnessControl(id: "rule.topic", text: $topic)
            } header: { Text("Topic") }
              footer: { Text("With a topic, the rule is added only to a message about it, when the memory search model is on.") }
        }
        .navigationTitle(ruleID == nil ? "New rule" : "Rule")
        // Save and Delete sit in the bar: the form is a lazy list, and a control below the text editor would not exist in the drawer's short view.
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save") { save() }.harnessControl(id: "rule.save") { save() }
            }
            if ruleID != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Delete", role: .destructive) { delete() }.harnessControl(id: "rule.delete") { delete() }
                }
            }
        }
        .onAppear { sheet.saveError = nil }
        .onChange(of: text) { _, _ in saved = false }
        .onChange(of: enabled) { _, _ in saved = false }
        .onChange(of: topic) { _, _ in saved = false }
        .task(id: "\(text)\u{0}\(topic.isEmpty)") { await measure() }
    }

    private func measure() async {
        let probe = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !probe.isEmpty else { sizeLine = "0 tokens"; return }
        let isTopic = !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let f = await store.fit(text: text, savedID: ruleID, topic: isTopic) {
            if isTopic {
                sizeLine = f.fits ? "\(f.tokens) tokens with its frame, fits (\(f.free) cells free)"
                                  : "\(f.tokens) tokens with its frame, would not fit: the history leaves \(f.free) cells free, so it is left out of a turn it matches"
            } else if !f.inPrompt { sizeLine = "\(f.tokens) tokens, not in use: it does not fit the window next to the persona, the mood instruction, the tools and the reply setting" }
            else { sizeLine = f.fits ? "\(f.tokens) tokens, fits (\(f.free) cells free)" : "\(f.tokens) tokens, in use, but the history has no free cells left (\(f.free))" }
        } else {
            sizeLine = "\(store.tokens(of: text)) tokens"
        }
    }

    private func save() {
        do {
            if let id = ruleID { _ = try store.update(id: id, text: text, enabled: enabled, topic: .some(topic)); saved = true } else {
                _ = try store.add(text: text, enabled: enabled, topic: topic)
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
