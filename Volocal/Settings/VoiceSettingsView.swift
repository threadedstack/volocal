import SwiftUI

/// S05: the Voice tab. Voice picker (select / preview / download), speech speed 0.75-1.5x, and end-of-utterance
/// sensitivity (how long a pause ends your turn, 150-1200 ms).
struct VoiceSettingsView: View {
    @ObservedObject private var store = SettingsStore.shared
    @ObservedObject private var voices: VoiceController

    init(voices: VoiceController = .shared) { self.voices = voices }

    private var speedBinding: Binding<Double> {
        Binding(get: { store.voice.speed }, set: { voices.setSpeed($0) })
    }
    private var eouBinding: Binding<Double> {
        Binding(get: { Double(store.voice.eouDebounceMs) }, set: { voices.setEou(Int($0.rounded())) })
    }
    private var speedText: Binding<String> {
        Binding(get: { String(format: "%.2f", store.voice.speed) }, set: { if let v = Double($0) { voices.setSpeed(v) } })
    }
    private var eouText: Binding<String> {
        Binding(get: { "\(store.voice.eouDebounceMs)" }, set: { if let v = Int($0) { voices.setEou(v) } })
    }

    var body: some View {
        List {
            Section("Voice") {
                ForEach(TTSManager.voiceNames, id: \.self) { name in row(name) }
                if let m = voices.message {
                    Text(m).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("voice.message")
                }
            }
            Section("Speech speed") {
                HStack {
                    Slider(value: speedBinding, in: VoiceSettings.speedRange, step: 0.05)
                        .harnessControl(id: "voice.speed", text: speedText)
                    Text(String(format: "%.2fx", store.voice.speed)).monospacedDigit().frame(width: 56, alignment: .trailing)
                }
            }
            Section {
                Toggle("Companion effect", isOn: Binding(get: { store.voice.companionEffect }, set: { voices.setCompanionEffect($0) }))
                    .harnessControl(id: "voice.companionEffect") { voices.setCompanionEffect(!store.voice.companionEffect) }
                Toggle("Breathing", isOn: Binding(get: { store.voice.breathing }, set: { voices.setBreathing($0) }))
                    .harnessControl(id: "voice.breathing") { voices.setBreathing(!store.voice.breathing) }
                    .padding(.leading, 20)
                    .disabled(!store.voice.companionEffect)
            }
            Section {
                HStack {
                    Slider(value: eouBinding, in: Double(VoiceSettings.eouRange.lowerBound)...Double(VoiceSettings.eouRange.upperBound), step: 25)
                        .harnessControl(id: "voice.eou", text: eouText)
                    Text("\(store.voice.eouDebounceMs) ms").monospacedDigit().frame(width: 66, alignment: .trailing)
                }
            } header: {
                Text("End-of-turn pause")
            } footer: {
                Text("How long you can pause before the assistant takes its turn. Shorter replies faster; longer waits through mid-sentence pauses.")
            }
        }
        .scrollContentBackground(.hidden)
        .onAppear { voices.startMonitoring(); voices.refresh() }
        .accessibilityIdentifier("settings.content.voice")
    }

    @ViewBuilder private func row(_ name: String) -> some View {
        let onDisk = voices.onDisk.contains(name)
        let selected = voices.effective == name
        let reason = voices.disabledReason(for: name)
        let busy = voices.downloading.contains(name)
        HStack(spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(name.capitalized).font(.headline)
                if let reason { Text(reason).font(.caption).foregroundStyle(.orange) }
                else if !onDisk { Text("Not downloaded").font(.caption).foregroundStyle(.secondary) }
                else if selected && SettingsStore.shared.voice.voiceName != name {
                    Text("Fallback for \(SettingsStore.shared.voice.voiceName)").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if busy {
                ProgressView().accessibilityIdentifier("voice.progress.\(name)")
            } else if onDisk {
                Button { Task { await voices.preview(name) } } label: {
                    Image(systemName: voices.previewing == name ? "speaker.wave.2.fill" : "play.circle")
                }
                .buttonStyle(.borderless)
                .harnessControl(id: "voice.preview.\(name)") { Task { await voices.preview(name) } }
                Button { Task { await voices.choose(name) } } label: { Image(systemName: "checkmark") }
                    .buttonStyle(.borderless)
                    .harnessControl(id: "voice.select.\(name)") { Task { await voices.choose(name) } }
            } else {
                Button { Task { await voices.download(name) } } label: { Image(systemName: "arrow.down.circle") }
                    .buttonStyle(.borderless)
                    .harnessControl(id: "voice.download.\(name)") { Task { await voices.download(name) } }
                    .disabled(reason != nil)
            }
        }
        .foregroundStyle(.white)
        .listRowBackground(Color.white.opacity(0.06))
    }
}
