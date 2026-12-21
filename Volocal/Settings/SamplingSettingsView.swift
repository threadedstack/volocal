import SwiftUI

/// S02: sampling sliders with PocketPal's ranges for the active model, a seed field and "Reset to model defaults".
/// Edits go to the live LLM and are stored per model.
struct SamplingSettingsView: View {
    @ObservedObject var model: BrainSettingsModel

    var body: some View {
        BrainSection("Sampling", anchor: "sampling") {
            ForEach(SamplingField.all) { f in
                if model.value("mirostat") > 0 || (f.key != "tau" && f.key != "eta") {
                    row(f)
                }
            }
            HStack {
                Text("Seed")
                Spacer()
                TextField("-1 = random", text: seedBinding)
                    .keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
                    .frame(maxWidth: 140)
                    .textFieldStyle(.roundedBorder)
                    .harnessControl(id: "brain.sampling.seed", text: seedBinding)
            }
            Button { model.resetSampling() } label: { Label("Reset to model defaults", systemImage: "arrow.counterclockwise") }
                .harnessControl(id: "brain.sampling.reset") { model.resetSampling() }
            Text("Sampler: \(model.sampling.chainDescription)").font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func row(_ f: SamplingField) -> some View {
        if let r = SamplingParams.ranges[f.key] {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(f.title)
                    Spacer()
                    Text(Self.format(model.value(f.key), f.decimals)).monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityIdentifier("brain.sampling.value.\(f.key)")
                }
                Slider(value: Binding(get: { min(r.max, max(r.min, model.value(f.key))) }, set: { model.setSampling(f.key, $0) }),
                       in: r.min...r.max, step: r.step)
                    .harnessControl(id: "brain.sampling.\(f.key)", text: Binding(
                        get: { Self.format(model.value(f.key), f.decimals) },
                        set: { if let v = Double($0) { model.setSampling(f.key, v) } }))
            }
        }
    }

    private var seedBinding: Binding<String> {
        Binding(get: { String(Int(model.value("seed"))) }, set: { if let v = Int($0.trimmingCharacters(in: .whitespaces)) { model.setSeed(v) } })
    }

    static func format(_ v: Double, _ decimals: Int) -> String { String(format: "%.\(decimals)f", v) }
}
