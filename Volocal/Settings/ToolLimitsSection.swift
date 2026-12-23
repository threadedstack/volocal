import SwiftUI

/// One row per tool that declares a time limit (none of the shipped tools does): the limit in seconds, with a reset to the tool's own value.
struct ToolLimitsSection: View {
    @ObservedObject private var limits = ToolLimits.shared

    var body: some View {
        if !limits.names.isEmpty {
            Section {
                ForEach(limits.names, id: \.self) { name in
                    HStack {
                        Text(name)
                        Spacer()
                        TextField("seconds", text: Binding(get: { String(Int((limits.seconds(for: name) ?? 0).rounded())) },
                                                           set: { if let v = Double($0) { limits.set(name, seconds: v) } }))
                            .keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 70)
                            .harnessControl(id: "tool.limit.\(name)", text: Binding(get: { String(Int((limits.seconds(for: name) ?? 0).rounded())) },
                                                                                  set: { if let v = Double($0) { limits.set(name, seconds: v) } }))
                        Text("s").foregroundStyle(.secondary)
                        if limits.isChanged(name) { Button("Reset") { limits.reset(name) }.harnessControl(id: "tool.reset.\(name)") { limits.reset(name) } }
                    }
                }
            } header: {
                Text("Tool time limits")
            } footer: {
                Text("A tool with a limit is stopped when it runs longer than this.")
            }
        }
    }
}
