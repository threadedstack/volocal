import AVFoundation
import Foundation
import Network
import NetworkExtension
import UIKit

private let logger = VLog.logger("perception")

/// `phone`: the screen, the charger and battery, the heat (UIKit, ProcessInfo).
@MainActor
final class PhoneSense: PerceptionSense {
    let word = "phone"
    let access = SenseAccess.granted
    private var write: (@MainActor (String) -> Void)?
    private var observers: [NSObjectProtocol] = []
    /// The lock notifications say whether the screen is dark; the app being in front says it is lit.
    private var unlocked = true

    func requestAccess() async {}

    func start(write: @escaping @MainActor (String) -> Void) {
        self.write = write
        UIDevice.current.isBatteryMonitoringEnabled = true
        unlocked = UIApplication.shared.isProtectedDataAvailable
        let nc = NotificationCenter.default
        func on(_ name: Notification.Name, _ body: @escaping @MainActor (PhoneSense) -> Void) {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let s = self { body(s) } }
            })
        }
        on(UIApplication.protectedDataDidBecomeAvailableNotification) { $0.unlocked = true; $0.publish() }
        on(UIApplication.protectedDataWillBecomeUnavailableNotification) { $0.unlocked = false; $0.publish() }
        for n in [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                  UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification,
                  ProcessInfo.thermalStateDidChangeNotification] {
            on(n) { $0.publish() }
        }
        publish()
    }
    func stop() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []; write = nil
        UIDevice.current.isBatteryMonitoringEnabled = false
    }

    private func publish() {
        let d = UIDevice.current
        let screenOn = UIApplication.shared.applicationState == .active || unlocked
        let charging = d.batteryState == .charging || d.batteryState == .full
        let level = d.batteryLevel >= 0 ? Int((d.batteryLevel * 100).rounded()) : nil
        let t = ProcessInfo.processInfo.thermalState
        write?(SenseWording.phone(screenOn: screenOn, charging: charging, battery: level, hot: t == .serious || t == .critical))
    }
}

/// `network`: Wi-Fi (its name when the system gives it), cellular or nothing, and whether the Mac's server answers `/v1/models`.
@MainActor
final class NetworkSense: PerceptionSense {
    let word = "network"
    private(set) var access = SenseAccess.granted
    private var write: (@MainActor (String) -> Void)?
    private var monitor: Network.NWPathMonitor?
    private var path: Network.NWPath?
    private var ssid: String?
    private var macReachable: Bool?
    private var checking: Task<Void, Never>?
    static let homeKey = "perception.homeSSID"
    /// Whether the phone is at home now (the Wi-Fi it is on then is the home Wi-Fi).
    var isAtHome: () -> Bool = { false }
    /// The base URL of the server that is the mind (`/v1`).
    var serverBase: () -> String = { SettingsStore.shared.llm.remote.baseURL }

    func requestAccess() async {}

    func start(write: @escaping @MainActor (String) -> Void) {
        self.write = write
        let m = Network.NWPathMonitor()
        m.pathUpdateHandler = { [weak self] p in Task { @MainActor in self?.pathChanged(p) } }
        m.start(queue: DispatchQueue(label: "volocal.perception.network"))
        monitor = m
    }
    func stop() { monitor?.cancel(); monitor = nil; checking?.cancel(); write = nil; path = nil }

    /// A poll tick: the server can go away without the path changing.
    func refresh() { checkMac(); readSSID() }

    private func pathChanged(_ p: Network.NWPath) {
        guard write != nil else { return }
        path = p
        readSSID()
        checkMac()
        publish()
    }

    private func readSSID() {
        guard path?.usesInterfaceType(.wifi) == true else { ssid = nil; publish(); return }
        NEHotspotNetwork.fetchCurrent { [weak self] net in
            Task { @MainActor in
                guard let self else { return }
                self.ssid = net?.ssid
                if let s = net?.ssid, self.isAtHome() { UserDefaults.standard.set(s, forKey: Self.homeKey) }
                self.publish()
            }
        }
    }

    private func checkMac() {
        checking?.cancel()
        let base = serverBase()
        checking = Task { @MainActor [weak self] in
            let ok = await Self.answers(base: base)
            guard !Task.isCancelled, let self else { return }
            self.macReachable = ok
            self.publish()
        }
    }

    /// The server answers `GET <base>/models` with a success.
    nonisolated static func answers(base: String) async -> Bool {
        guard let url = RemoteOpenAIProvider.endpoint(base: base, path: "models") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3
        guard let (_, resp) = try? await URLSession.shared.data(for: req), let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    private func publish() {
        guard let p = path else { return }
        let link: SenseWording.Link
        if p.status != .satisfied { link = .offline }
        else if p.usesInterfaceType(.wifi) {
            let home = ssid != nil && ssid == UserDefaults.standard.string(forKey: Self.homeKey)
            link = .wifi(name: ssid, home: home)
        } else if p.usesInterfaceType(.cellular) { link = .cellular }
        else if p.usesInterfaceType(.wiredEthernet) { link = .wired }
        else { link = .offline }
        write?(SenseWording.network(link, macReachable: link == .offline ? nil : macReachable))
    }
}

/// `audio`: where the sound goes now, the phone's speaker, headphones, the car (AVAudioSession's route).
@MainActor
final class AudioRouteSense: PerceptionSense {
    let word = "audio"
    let access = SenseAccess.granted
    private var write: (@MainActor (String) -> Void)?
    private var observer: NSObjectProtocol?

    func requestAccess() async {}
    func start(write: @escaping @MainActor (String) -> Void) {
        self.write = write
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.publish() }
        }
        publish()
    }
    func stop() { if let o = observer { NotificationCenter.default.removeObserver(o) }; observer = nil; write = nil }

    private func publish() {
        guard let out = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return }
        write?(SenseWording.audioRoute(port: out.portType.rawValue, name: out.portName))
    }
}
