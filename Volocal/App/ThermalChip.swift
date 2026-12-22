import SwiftUI

/// Status chip with a thermometer glyph, shown while the governor is throttling (serious/critical).
struct ThermalChip: View {
    @ObservedObject private var governor = ThermalGovernor.shared
    /// True while the chip is actually in the view tree (harness `thermal` state reads it).
    @MainActor static var mounted = false

    var body: some View {
        if governor.policy.showGlyph {
            HStack(spacing: 4) {
                Image(systemName: governor.level == .critical ? "thermometer.sun.fill" : "thermometer.medium")
                Text("Cooling \(governor.policy.faceFPS) fps")
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(governor.level == .critical ? Color.red : Color.orange, in: Capsule())
            .harnessFrame("thermal.chip")
            .padding(.top, 4).padding(.leading, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Device is hot, running in reduced mode")
            .accessibilityIdentifier("thermal.chip")
            .onAppear { ThermalChip.mounted = true }
            .onDisappear { ThermalChip.mounted = false }
        }
    }
}
