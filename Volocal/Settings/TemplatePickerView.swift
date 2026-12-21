import SwiftUI

/// S02: chat template choice (Auto from the model file, or a preset), the thinking toggle, and the sample prompt rendered with
/// the template in force.
struct TemplatePickerView: View {
    @ObservedObject var model: BrainSettingsModel

    private var previewBinding: Binding<String> { Binding(get: { model.templatePreview }, set: { _ in }) }

    var body: some View {
        BrainSection("Chat template", anchor: "template") {
            Button { Task { await model.chooseTemplate(BrainSettingsModel.autoTemplateID) } } label: {
                ChoiceLabel(on: model.templateChoice == BrainSettingsModel.autoTemplateID, title: "Auto (from the model)", detail: model.autoTemplateLabel)
            }
            .buttonStyle(.plain)
            .harnessControl(id: "brain.template.auto") { Task { await model.chooseTemplate(BrainSettingsModel.autoTemplateID) } }
            ForEach(ChatTemplates.all) { t in
                Button { Task { await model.chooseTemplate(t.id) } } label: {
                    ChoiceLabel(on: model.templateChoice == t.id, title: t.displayName, detail: nil)
                }
                .buttonStyle(.plain)
                .harnessControl(id: "brain.template.\(t.id)") { Task { await model.chooseTemplate(t.id) } }
            }
            Toggle(isOn: Binding(get: { model.thinking == .on }, set: { model.setThinking($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Thinking")
                    Text(model.thinkingSupported ? "Let the model reason before it answers (slower)." : "This template has no reasoning block.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(!model.thinkingSupported)
            .harnessControl(id: "brain.thinking") { model.setThinking(model.thinking != .on) }
            VStack(alignment: .leading, spacing: 4) {
                Text("Preview of what the model is sent").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: previewBinding)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(minHeight: 150)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                    .disabled(true)
                    .harnessControl(id: "brain.template.preview", text: previewBinding)
            }
        }
    }
}

private struct ChoiceLabel: View {
    let on: Bool
    let title: String
    let detail: String?

    var body: some View {
        HStack {
            Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
        }
    }
}
