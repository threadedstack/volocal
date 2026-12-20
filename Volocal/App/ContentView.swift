import SwiftUI

struct ContentView: View {
    @EnvironmentObject var modelManager: UnifiedModelManager
    @ObservedObject private var settings = SettingsStore.shared

    var body: some View {
        VStack(spacing: 0) {
            PipelineView()
            if settings.keychainReadError != nil { KeychainErrorBanner() }
        }
    }
}

/// Shown when the Keychain read of the remote API key failed (A06). The key is unknown, not empty, so the
/// user is told instead of silently seeing a blank key and an unexplained remote auth failure.
struct KeychainErrorBanner: View {
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text("The remote API key could not be read from the Keychain. Remote LLM requests are unavailable until the key is re-entered. Local AI is unaffected.")
                .font(.footnote)
        }
        .foregroundStyle(.white)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.9))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.keychainError")
    }
}
