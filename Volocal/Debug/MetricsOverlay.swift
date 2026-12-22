import SwiftUI

/// Always-visible compact debug overlay showing real-time system metrics.
struct MetricsOverlay: View {
    @EnvironmentObject var metrics: SystemMetrics
    @ObservedObject private var settings = SettingsStore.shared
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        // The face screen stays clean: metrics show only when `face.metricsOverlay` is on.
        if settings.face.metricsOverlay { bar }
    }

    private var bar: some View {
        HStack(spacing: 6) {
            Label("\(metrics.memoryMB, specifier: "%.0f") MB", systemImage: "memorychip")
            Text("·")
            Label("\(metrics.cpuPercent, specifier: "%.0f")%", systemImage: "cpu")
            Text("·")
            Text(metrics.thermalStateLabel)
                .foregroundStyle(thermalColor)
        }
        .font(.caption2.monospacedDigit())
        .padding(8)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .harnessFrame("metrics.bar")
        .padding(.horizontal, 12)
        // F08: top centre in portrait; in landscape that is the face's brow, so the bar takes the free corner.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: verticalSizeClass == .compact ? .bottomTrailing : .top)
        .allowsHitTesting(false)
    }

    private var thermalColor: Color {
        switch metrics.thermalState {
        case .nominal: return .green
        case .fair: return .yellow
        case .serious: return .orange
        case .critical: return .red
        @unknown default: return .gray
        }
    }
}
