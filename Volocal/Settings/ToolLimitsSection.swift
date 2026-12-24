import SwiftUI

/// One row per tool that declares a time limit (none of the shipped tools does): the limit in seconds, with a reset to the tool's own value.
struct ToolLimitsSection: View {
    @ObservedObject private var limits = ToolLimits.shared

    var body: some View {
        if !limits.names.isEmpty {
            Section {
                ForEach(limits.names, id: \.self) { name in ToolLimitRow(name: name, limits: limits) }
            } header: {
                Text("Tool time limits")
            } footer: {
                Text("A tool with a limit is stopped when it runs longer than this.")
            }
        }
    }
}

/// The text is the user's own while they edit (it can be cleared); it is validated and saved on submit, and a value that is not a number above
/// zero goes back to the limit in force.
private struct ToolLimitRow: View {
    let name: String
    @ObservedObject var limits: ToolLimits
    @State private var text = ""
    @FocusState private var focused: Bool

    private var current: String { limits.seconds(for: name).map { String(format: "%g", $0) } ?? "" }
    private func commit() {
        if let v = Double(text.trimmingCharacters(in: .whitespaces)), v > 0, String(format: "%g", v) != current { limits.set(name, seconds: v) }
        text = current
    }

    var body: some View {
        HStack {
            Text(name)
            Spacer()
            TextField("seconds", text: $text)
                .keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(width: 90)
                .focused($focused)
                .onSubmit(commit)
                .onChange(of: focused) { if !$0 { commit() } }
                .onChange(of: text) { if focused, let v = Double($0.trimmingCharacters(in: .whitespaces)), v > 0, v != limits.seconds(for: name) { limits.set(name, seconds: v) } }
                .harnessControl(id: "tool.limit.\(name)", text: Binding(get: { text }, set: { text = $0; commit() }))
            Text("s").foregroundStyle(.secondary)
            if limits.isChanged(name) {
                Button("Reset") { limits.reset(name); text = current }.harnessControl(id: "tool.reset.\(name)") { limits.reset(name); text = current }
            }
        }
        .onAppear { text = current }
    }
}
