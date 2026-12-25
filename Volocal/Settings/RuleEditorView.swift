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
    @State private var memory: Bool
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
        _memory = State(initialValue: saved?.memory ?? false)
    }

    var body: some View {
        // A scroll view of a plain stack, not a lazy form: every field is built, so the text and the topic are both reachable (scrolling) and both
        // registered for the harness whatever the height of the drawer's view.
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let e = sheet.saveError {
                    Text(e).foregroundStyle(.red).accessibilityIdentifier("rule.saveError")
                }
                Toggle("On", isOn: $enabled).harnessControl(id: "rule.enabled") { enabled.toggle() }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Rule").font(.footnote).foregroundStyle(.secondary)
                    TextEditor(text: $text).frame(minHeight: 160).scrollContentBackground(.hidden)
                        .padding(6).background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                        .harnessControl(id: "rule.text", text: $text)
                    Text(sizeLine).font(.caption.monospacedDigit()).foregroundStyle(.secondary).accessibilityIdentifier("rule.size")
                    if saved { Text("Saved").foregroundStyle(.secondary).accessibilityIdentifier("rule.saved") }
                    Text(memory ? "The model that writes a memory note follows this when it decides what to keep and what to leave out. It is sent to the remote server when one is set up."
                                : "The model follows this in every reply. It is sent to the remote server when one is set up.").font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("For writing memory notes", isOn: $memory).harnessControl(id: "rule.memory") { memory.toggle() }
                if !memory {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Topic").font(.footnote).foregroundStyle(.secondary)
                    TextField("Topic (empty: every reply)", text: $topic).textFieldStyle(.roundedBorder).harnessControl(id: "rule.topic", text: $topic)
                    Text("With a topic, the rule is added only to a message about it, when the memory search model is on.").font(.footnote).foregroundStyle(.secondary)
                }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(ruleID == nil ? "New rule" : "Rule")
        // Save and Delete sit in the bar, so they are on screen in the drawer's short view without scrolling past the text editor.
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
        .onChange(of: memory) { _, _ in saved = false }
        .task(id: "\(text)\u{0}\(topic.isEmpty)\u{0}\(memory)") { await measure() }
    }

    private func measure() async {
        let probe = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !probe.isEmpty else { sizeLine = "0 tokens"; return }
        if memory { sizeLine = "\(store.tokens(of: text)) tokens, added to the prompt of every memory note"; return }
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
            if let id = ruleID { _ = try store.update(id: id, text: text, enabled: enabled, topic: .some(topic), memory: memory); saved = true } else {
                _ = try store.add(text: text, enabled: enabled, topic: topic, memory: memory)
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
