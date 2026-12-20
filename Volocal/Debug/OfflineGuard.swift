#if DEBUG
import Foundation
import Network

/// DEBUG in-process network kill. `-VolocalOffline 1` (launch argument, read in
/// `VolocalApp.init`) makes every URLSession request fail with `notConnectedToInternet` and
/// records the host in `blockedHosts` / `blockedAttempts`. Covers `URLSession.shared` and every
/// session built from `URLSessionConfiguration.default/.ephemeral` (the class getters are
/// swizzled to prepend the blocking protocol), which includes third-party downloaders.
/// Three further layers close the holes URLSessionConfiguration swizzling cannot reach:
///  - `NSURLSessionTask.resume` is swizzled: a task whose session does not carry the blocking
///    protocol (a background session, which nsurlsessiond runs out of process, or any session
///    created BEFORE the guard was enabled) is recorded and cancelled before it starts.
///  - `NetHook/VLNetHook.c` rebinds `connect`, `connectx`, `sendto`, `getaddrinfo` and
///    `nw_connection_start` in every loaded image (fishhook), covering raw sockets, CFStream and
///    Network.framework (`NWConnection`). Loopback and AF_UNIX stay allowed.
/// A boot with models on disk must leave `blockedAttempts == 0` (offline-first guarantee).
final class OfflineGuard: @unchecked Sendable {
    static let shared = OfflineGuard()

    private let lock = NSLock()
    private var _enabled = false
    private var _hosts: [String: Int] = [:]
    private var _kinds: [String: Int] = [:]
    private var swizzled = false

    var enabled: Bool { lock.lock(); defer { lock.unlock() }; return _enabled }
    var blockedAttempts: Int { lock.lock(); defer { lock.unlock() }; return _hosts.values.reduce(0, +) }
    var blockedHosts: [String: Int] { lock.lock(); defer { lock.unlock() }; return _hosts }

    /// Per-mechanism counts ("urlprotocol", "background-session", "foreign-session", "connect", ...).
    var blockedKinds: [String: Int] { lock.lock(); defer { lock.unlock() }; return _kinds }

    func record(host: String, kind: String = "urlprotocol") {
        lock.lock(); _hosts[host, default: 0] += 1; _kinds[kind, default: 0] += 1; lock.unlock()
    }

    func reset() { lock.lock(); _hosts = [:]; _kinds = [:]; lock.unlock() }

    func setEnabled(_ on: Bool) {
        lock.lock(); _enabled = on; let needSwizzle = !swizzled; if on { swizzled = true }; lock.unlock()
        if on {
            URLProtocol.registerClass(OfflineBlockingURLProtocol.self)
            if needSwizzle { Self.swizzleConfigurations(); Self.swizzleTaskResume() }
            vl_nethook_install()
        }
    }

    /// Reads `-VolocalOffline 1` from the launch arguments.
    func configureFromLaunchArguments() {
        if UserDefaults.standard.bool(forKey: "VolocalOffline") { setEnabled(true) }
    }

    /// Returns true when `task` was recorded and cancelled (its session cannot be intercepted).
    fileprivate func interceptTask(_ obj: AnyObject) -> Bool {
        guard enabled, let task = obj as? URLSessionTask,
              let scheme = task.originalRequest?.url?.scheme?.lowercased(), ["http","https","ws","wss"].contains(scheme)
        else { return false }
        let session = task.value(forKey: "session") as? URLSession
        if let session {
            if session === URLSession.shared && session.configuration.identifier == nil { return false }
            let cfg = session.configuration
            if cfg.identifier == nil, (cfg.protocolClasses ?? []).contains(where: { $0 == OfflineBlockingURLProtocol.self }) { return false }
            record(host: task.originalRequest?.url?.host ?? "?", kind: cfg.identifier != nil ? "background-session" : "foreign-session")
        } else {
            record(host: task.originalRequest?.url?.host ?? "?", kind: "foreign-session")
        }
        task.cancel()
        return true
    }

    private static func swizzleTaskResume() {
        let sel = NSSelectorFromString("resume")
        guard let m = class_getInstanceMethod(URLSessionTask.self, sel) else { return }
        let orig = method_getImplementation(m)
        typealias F = @convention(c) (AnyObject, Selector) -> Void
        let block: @convention(block) (AnyObject) -> Void = { obj in
            if OfflineGuard.shared.interceptTask(obj) { return }
            unsafeBitCast(orig, to: F.self)(obj, sel)
        }
        method_setImplementation(m, imp_implementationWithBlock(block))
    }

    private static func swizzleConfigurations() {
        for (orig, new) in [(NSSelectorFromString("defaultSessionConfiguration"), NSSelectorFromString("vl_default")),
                            (NSSelectorFromString("ephemeralSessionConfiguration"), NSSelectorFromString("vl_ephemeral"))] {
            guard let m1 = class_getClassMethod(URLSessionConfiguration.self, orig),
                  let m2 = class_getClassMethod(URLSessionConfiguration.self, new) else { continue }
            method_exchangeImplementations(m1, m2)
        }
    }
}

/// Called from VLNetHook.c for every non-loopback socket / DNS / Network.framework attempt.
@_cdecl("vl_offline_block")
func vl_offline_block(_ kind: UnsafePointer<CChar>?, _ host: UnsafePointer<CChar>?) -> Bool {
    let g = OfflineGuard.shared
    guard g.enabled else { return false }
    g.record(host: host.map { String(cString: $0) } ?? "?", kind: kind.map { String(cString: $0) } ?? "socket")
    return true
}

/// `NWConnection.start(queue:)` interposer callback. True means the C hook must NOT call the real start.
@_cdecl("vl_offline_nwconnection_block")
func vl_offline_nwconnection_block(_ p: UnsafeMutableRawPointer) -> Bool {
    let g = OfflineGuard.shared
    guard g.enabled else { return false }
    let conn = Unmanaged<NWConnection>.fromOpaque(p).takeUnretainedValue()
    let host: String
    switch conn.endpoint {
    case .hostPort(let h, _):
        switch h {
        case .ipv4(let a): if a.isLoopback { return false }; host = "\(a)"
        case .ipv6(let a): if a.isLoopback { return false }; host = "\(a)"
        case .name(let n, _): if n == "localhost" { return false }; host = n
        @unknown default: host = "?"
        }
    case .unix: return false
    case .service(let name, _, _, _): host = "bonjour:\(name)"
    case .url(let u): host = u.host ?? "url"
    default: host = "?"
    }
    g.record(host: host, kind: "nwconnection")
    return true
}

/// Number of Network.framework `start` calls that were denied (the real start was never invoked) and the
/// number let through to the real start. Used as evidence that blocked starts never reach the framework.
final class NWStartCounters: @unchecked Sendable {
    static let shared = NWStartCounters()
    private let lock = NSLock()
    private var _denied = 0, _passed = 0
    var denied: Int { lock.lock(); defer { lock.unlock() }; return _denied }
    var passed: Int { lock.lock(); defer { lock.unlock() }; return _passed }
    func deny() { lock.lock(); _denied += 1; lock.unlock() }
    func pass() { lock.lock(); _passed += 1; lock.unlock() }
    func reset() { lock.lock(); _denied = 0; _passed = 0; lock.unlock() }
}

@_cdecl("vl_offline_start_passed")
func vl_offline_start_passed() { NWStartCounters.shared.pass() }

// The real `start` is never called for a blocked object. To keep callers' state machines correct the guard
// marks the (never started) object cancelled and delivers `.cancelled` to its state handler on the caller's
// queue. Nothing in this path touches Network.framework's connection machinery.
@_cdecl("vl_offline_nwconnection_deny")
func vl_offline_nwconnection_deny(_ p: UnsafeMutableRawPointer, _ q: DispatchQueue) {
    let conn = Unmanaged<NWConnection>.fromOpaque(p).takeUnretainedValue()
    NWStartCounters.shared.deny()
    let handler = conn.stateUpdateHandler   // read before cancel(): cancel may clear it
    conn.cancel()   // never started: no path evaluation, no socket
    q.async { (handler ?? conn.stateUpdateHandler)?(.cancelled) }
}

@_cdecl("vl_offline_nwgroup_deny")
func vl_offline_nwgroup_deny(_ p: UnsafeMutableRawPointer, _ q: DispatchQueue) {
    let group = Unmanaged<NWConnectionGroup>.fromOpaque(p).takeUnretainedValue()
    NWStartCounters.shared.deny()
    let handler = group.stateUpdateHandler   // read before cancel(): cancel may clear it
    group.cancel()
    q.async { (handler ?? group.stateUpdateHandler)?(.cancelled) }
}

@_cdecl("vl_offline_nwbrowser_deny")
func vl_offline_nwbrowser_deny(_ p: UnsafeMutableRawPointer, _ q: DispatchQueue) {
    let browser = Unmanaged<NWBrowser>.fromOpaque(p).takeUnretainedValue()
    NWStartCounters.shared.deny()
    let handler = browser.stateUpdateHandler   // read before cancel(): cancel may clear it
    browser.cancel()
    q.async { (handler ?? browser.stateUpdateHandler)?(.cancelled) }
}

/// `NWBrowser.start(queue:)` (Bonjour / LAN discovery always leaves the device).
@_cdecl("vl_offline_nwbrowser_block")
func vl_offline_nwbrowser_block(_ p: UnsafeMutableRawPointer) -> Bool {
    let g = OfflineGuard.shared
    guard g.enabled else { return false }
    g.record(host: "bonjour-browse", kind: "nwbrowser")
    return true
}

/// `NWConnectionGroup.start(queue:)` interposer callback (multicast groups always leave the device).
@_cdecl("vl_offline_nwgroup_block")
func vl_offline_nwgroup_block(_ p: UnsafeMutableRawPointer) -> Bool {
    let g = OfflineGuard.shared
    guard g.enabled else { return false }
    g.record(host: "multicast-group", kind: "nwconnectiongroup")
    return true
}

final class OfflineBlockingURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        guard OfflineGuard.shared.enabled, let scheme = request.url?.scheme?.lowercased() else { return false }
        return ["http", "https", "ws", "wss"].contains(scheme)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        OfflineGuard.shared.record(host: request.url?.host ?? request.url?.scheme ?? "?")
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

extension URLSessionConfiguration {
    // After exchange, calling vl_default() runs the ORIGINAL `default` getter.
    @objc class func vl_default() -> URLSessionConfiguration {
        let c = vl_default()
        guard OfflineGuard.shared.enabled else { return c }
        c.protocolClasses = [OfflineBlockingURLProtocol.self] + (c.protocolClasses ?? [])
        return c
    }
    @objc class func vl_ephemeral() -> URLSessionConfiguration {
        let c = vl_ephemeral()
        guard OfflineGuard.shared.enabled else { return c }
        c.protocolClasses = [OfflineBlockingURLProtocol.self] + (c.protocolClasses ?? [])
        return c
    }
}
#endif
