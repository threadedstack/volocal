import SwiftUI

/// Strings and labels of the Camera tab (kept apart from the view so tests can read them).
enum CameraCopy {
    static func title(_ m: CameraMode) -> String {
        switch m {
        case .off: return "Off"
        case .onRequest: return "On request"
        case .continuous: return "Continuous"
        }
    }

    static func detail(_ m: CameraMode) -> String {
        switch m {
        case .off: return "The camera stays off."
        case .onRequest: return "Ask it to look: \"what am I holding?\". It takes one picture when you do."
        case .continuous: return "It watches like video: a frame every interval is part of what you say."
        }
    }

    static func permissionLine(_ p: CameraPermission) -> String {
        switch p {
        case .notDetermined: return "Not asked yet"
        case .authorized: return "Allowed"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        }
    }
}

/// The Camera tab (V03): camera mode, front/back, the continuous interval, camera permission and the vision model status.
struct CameraSettingsView: View {
    @ObservedObject private var store: SettingsStore
    @ObservedObject private var camera: CameraService

    init(store: SettingsStore = .shared, camera: CameraService = .shared) {
        self.store = store
        self.camera = camera
    }

    private var intervalBinding: Binding<Double> {
        Binding(get: { Double(store.camera.intervalMs) }, set: { store.camera.intervalMs = CameraSettings.clampedInterval(Int($0.rounded())) })
    }
    private var intervalText: Binding<String> {
        Binding(get: { "\(store.camera.intervalMs)" }, set: { if let v = Int($0) { store.camera.intervalMs = CameraSettings.clampedInterval(v) } })
    }

    private func choose(_ m: CameraMode) {
        store.camera.mode = m
        if m != .off, camera.permission == .notDetermined { Task { await camera.requestPermission() } }
    }

    var body: some View {
        List {
            ToolLimitsSection()
            Section {
                modeRow
                let blocked = CameraMode.allCases.compactMap { m in CameraAvailability.reason(for: m, permission: camera.permission, visionBlocker: camera.visionBlocker()) }.first
                Text(blocked ?? CameraCopy.detail(store.camera.mode)).font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("camera.modeDetail")
            } header: {
                Text("Camera mode")
            }
            .listRowBackground(Color.white.opacity(0.06))

            if store.camera.mode == .continuous {
                Section {
                    HStack {
                        Slider(value: intervalBinding, in: Double(CameraSettings.intervalRange.lowerBound)...Double(CameraSettings.intervalRange.upperBound), step: 50)
                            .harnessControl(id: "camera.interval", text: intervalText)
                        Text("\(store.camera.intervalMs) ms").monospacedDigit().frame(width: 70, alignment: .trailing)
                    }
                } header: {
                    Text("Frame interval")
                } footer: {
                    Text("Time between frames. Shorter gives the AI more frames per turn and takes more work.")
                }
                .listRowBackground(Color.white.opacity(0.06))
            }

            Section("Which camera") {
                positionRow
            }
            .listRowBackground(Color.white.opacity(0.06))

            Section {
                HStack {
                    Text("Permission")
                    Spacer()
                    Text(CameraCopy.permissionLine(camera.permission)).foregroundStyle(.secondary)
                        .accessibilityIdentifier("camera.permission")
                }
                switch camera.permission {
                case .notDetermined:
                    Button("Allow camera") { Task { await camera.requestPermission() } }
                        .harnessControl(id: "camera.permission.allow") { Task { await camera.requestPermission() } }
                case .denied:
                    Text("Volocal cannot use the camera because access is off. Turn on Camera for Volocal in iOS Settings; the camera modes stay off until then.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Open iOS Settings") { camera.openSystemSettings() }
                        .harnessControl(id: "camera.permission.openSettings") { camera.openSystemSettings() }
                case .restricted:
                    Text("Camera access is restricted on this device (Screen Time or a profile).").font(.footnote).foregroundStyle(.secondary)
                case .authorized:
                    HStack {
                        Text("Camera")
                        Spacer()
                        Text(camera.isRunning ? "Running" : "Stopped").foregroundStyle(.secondary)
                            .accessibilityIdentifier("camera.running")
                    }
                }
                if let status = camera.visionStatus() {
                    HStack(alignment: .top) {
                        Text("Vision model")
                        Spacer()
                        Text(status).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("camera.visionStatus")
                    }
                }
                if let download = camera.visionDownload() {
                    Button("Download vision projector") { download() }
                        .harnessControl(id: "camera.visionDownload") { download() }
                }
            } header: {
                Text("Status")
            }
            .listRowBackground(Color.white.opacity(0.06))
        }
        .listSectionSpacing(.compact)
        .scrollContentBackground(.hidden)
        .foregroundStyle(.white)
        .onAppear { camera.refreshPermission() }
        .accessibilityIdentifier("settings.content.camera")
    }

    private var modeRow: some View {
        HStack(spacing: 6) {
            ForEach(CameraMode.allCases, id: \.self) { m in
                let on = store.camera.mode == m
                let blocked = CameraAvailability.reason(for: m, permission: camera.permission, visionBlocker: camera.visionBlocker()) != nil
                Button { choose(m) } label: {
                    Text(CameraCopy.title(m)).font(.footnote.weight(on ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(on ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                        .opacity(blocked && !on ? 0.4 : 1)
                }
                .buttonStyle(.borderless)
                .disabled(blocked && !on)
                .accessibilityAddTraits(on ? .isSelected : [])
                .harnessControl(id: "camera.mode.\(m.rawValue)") { choose(m) }
            }
        }
    }

    private var positionRow: some View {
        HStack(spacing: 6) {
            ForEach(CameraPosition.allCases, id: \.self) { p in
                let on = store.camera.position == p
                Button { store.camera.position = p } label: {
                    Text(p.rawValue.capitalized).font(.footnote.weight(on ? .semibold : .regular))
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(on ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.borderless)
                .accessibilityAddTraits(on ? .isSelected : [])
                .harnessControl(id: "camera.position.\(p.rawValue)") { store.camera.position = p }
            }
        }
    }
}
