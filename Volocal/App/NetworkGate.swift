import Foundation
import Network

private let logger = VLog.logger("net")

enum NetworkKind: String, Sendable {
    /// Model, catalog and voice-file downloads (Hugging Face, FluidAudio repos).
    case download
    /// The remote LLM server.
    case remote
    /// The web source of `knowledge_search` (Brave).
    case search
}

enum NetworkGateError: Error, Equatable, LocalizedError, Sendable {
    /// The device has no usable network path.
    case offline(NetworkKind)
    /// `.localOnly` never calls the remote server.
    case localOnly

    var errorDescription: String? {
        switch self {
        case .offline(.download): return "No network connection. Connect to the internet to download this; everything already on the device keeps working."
        case .offline(.remote): return "No network connection to the remote server."
        case .offline(.search): return "No network connection for the web search."
        case .localOnly: return "The remote server is not used in local-only mode."
        }
    }
}

/// Reachability as the gate sees it (from `NWPathMonitor`).
enum NetworkPathState: String, Sendable {
    case unknown, satisfied, unsatisfied, requiresConnection
}

/// The single door every app-initiated network use passes through (X01). Boot never calls it: with the models on
/// disk nothing in the boot path may need the network. A download or remote call first asks `allow(_:)`, which
/// refuses with a clear error when there is no path (or the mode forbids the remote), so the caller reports it
/// instead of starting a request that can only fail. `NWPathMonitor` is passive (it sends no packets).
final class NetworkGate: @unchecked Sendable {
    static let shared = NetworkGate()

    private let lock = NSLock()
    private var _state: NetworkPathState = .unknown
    private var _interface = "unknown"
    private var _expensive = false
    private var _checks: [String: Int] = [:]
    private var _denied: [String: Int] = [:]
    private var monitor: NWPathMonitor?

    /// Posted on the main queue whenever the path state changes.
    static let didChange = Notification.Name("NetworkGateDidChange")

    var state: NetworkPathState { lock.lock(); defer { lock.unlock() }; return _state }
    var interface: String { lock.lock(); defer { lock.unlock() }; return _interface }
    var isExpensive: Bool { lock.lock(); defer { lock.unlock() }; return _expensive }
    /// `allow` calls per kind and how many of them were refused.
    var checks: [String: Int] { lock.lock(); defer { lock.unlock() }; return _checks }
    var denied: [String: Int] { lock.lock(); defer { lock.unlock() }; return _denied }

    /// No usable path now (or the DEBUG network kill is on).
    var isOffline: Bool {
        #if DEBUG
        if OfflineGuard.shared.enabled { return true }
        #endif
        return state == .unsatisfied
    }

    /// Short text for the drawer.
    var label: String {
        switch state {
        case .unknown: return "Network: checking"
        case .satisfied: return "Network: \(interface)\(isExpensive ? " (metered)" : "")"
        case .unsatisfied: return "Offline"
        case .requiresConnection: return "Network: waiting for connection"
        }
    }

    /// Starts the path monitor (idempotent). Called once from the app at launch; tests and tools never need it.
    func start() {
        lock.lock()
        guard monitor == nil else { lock.unlock(); return }
        let m = NWPathMonitor()
        monitor = m
        lock.unlock()
        m.pathUpdateHandler = { [weak self] path in self?.apply(path) }
        m.start(queue: DispatchQueue(label: "volocal.networkgate"))
    }

    private func apply(_ path: NWPath) {
        let s: NetworkPathState
        switch path.status {
        case .satisfied: s = .satisfied
        case .unsatisfied: s = .unsatisfied
        case .requiresConnection: s = .requiresConnection
        @unknown default: s = .unknown
        }
        let iface = Self.interfaceName(path)
        lock.lock()
        let changed = s != _state || iface != _interface
        _state = s; _interface = iface; _expensive = path.isExpensive
        lock.unlock()
        guard changed else { return }
        logger.info("[net] path=\(s.rawValue) interface=\(iface) expensive=\(path.isExpensive)")
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    private static func interfaceName(_ path: NWPath) -> String {
        if path.usesInterfaceType(.wifi) { return "Wi-Fi" }
        if path.usesInterfaceType(.cellular) { return "Cellular" }
        if path.usesInterfaceType(.wiredEthernet) { return "Ethernet" }
        if path.usesInterfaceType(.other) { return "Other" }
        return "none"
    }

    /// Pure decision: `nil` = allowed. An unknown path (monitor not reported yet) is allowed, so a request is never
    /// refused only because the monitor is slow; the request itself then fails normally if there is no network.
    static func decide(_ kind: NetworkKind, path: NetworkPathState, mode: LLMMode?) -> NetworkGateError? {
        if kind == .remote, mode == .localOnly { return .localOnly }
        if path == .unsatisfied { return .offline(kind) }
        return nil
    }

    /// Throws when `kind` of network use must not start. `mode` is the LLM mode for `.remote` callers that know it.
    /// Every call is counted; under the DEBUG network kill a call is also recorded as a blocked attempt (a boot or
    /// conversation that reaches the gate while "offline" is a bug the proof must catch).
    func allow(_ kind: NetworkKind, mode: LLMMode? = nil) throws {
        let verdict = Self.decide(kind, path: state, mode: mode)
        lock.lock()
        _checks[kind.rawValue, default: 0] += 1
        if verdict != nil { _denied[kind.rawValue, default: 0] += 1 }
        lock.unlock()
        #if DEBUG
        if OfflineGuard.shared.enabled {
            OfflineGuard.shared.record(host: "gate-\(kind.rawValue)", kind: "gate")
            logger.info("[net] gate kind=\(kind.rawValue) blocked=offline-kill")
            throw verdict ?? NetworkGateError.offline(kind)
        }
        #endif
        if let verdict {
            logger.info("[net] gate kind=\(kind.rawValue) denied=\(verdict)")
            throw verdict
        }
    }

    static func allow(_ kind: NetworkKind, mode: LLMMode? = nil) throws { try shared.allow(kind, mode: mode) }

    var json: [String: Any] {
        ["path": state.rawValue, "interface": interface, "expensive": isExpensive, "checks": checks, "denied": denied]
    }
}
