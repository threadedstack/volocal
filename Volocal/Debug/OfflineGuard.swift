#if DEBUG
import Foundation

/// DEBUG in-process network kill. `-VolocalOffline 1` (launch argument, read in
/// `VolocalApp.init`) makes every URLSession request fail with `notConnectedToInternet` and
/// records the host in `blockedHosts` / `blockedAttempts`. Covers `URLSession.shared` and every
/// session built from `URLSessionConfiguration.default/.ephemeral` (the class getters are
/// swizzled to prepend the blocking protocol), which includes third-party downloaders.
/// A boot with models on disk must leave `blockedAttempts == 0` (offline-first guarantee).
final class OfflineGuard: @unchecked Sendable {
    static let shared = OfflineGuard()

    private let lock = NSLock()
    private var _enabled = false
    private var _hosts: [String: Int] = [:]
    private var swizzled = false

    var enabled: Bool { lock.lock(); defer { lock.unlock() }; return _enabled }
    var blockedAttempts: Int { lock.lock(); defer { lock.unlock() }; return _hosts.values.reduce(0, +) }
    var blockedHosts: [String: Int] { lock.lock(); defer { lock.unlock() }; return _hosts }

    func record(host: String) {
        lock.lock(); _hosts[host, default: 0] += 1; lock.unlock()
    }

    func reset() { lock.lock(); _hosts = [:]; lock.unlock() }

    func setEnabled(_ on: Bool) {
        lock.lock(); _enabled = on; let needSwizzle = !swizzled; if on { swizzled = true }; lock.unlock()
        if on {
            URLProtocol.registerClass(OfflineBlockingURLProtocol.self)
            if needSwizzle { Self.swizzleConfigurations() }
        }
    }

    /// Reads `-VolocalOffline 1` from the launch arguments.
    func configureFromLaunchArguments() {
        if UserDefaults.standard.bool(forKey: "VolocalOffline") { setEnabled(true) }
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

final class OfflineBlockingURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        guard OfflineGuard.shared.enabled, let scheme = request.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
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
        c.protocolClasses = [OfflineBlockingURLProtocol.self] + (c.protocolClasses ?? [])
        return c
    }
    @objc class func vl_ephemeral() -> URLSessionConfiguration {
        let c = vl_ephemeral()
        c.protocolClasses = [OfflineBlockingURLProtocol.self] + (c.protocolClasses ?? [])
        return c
    }
}
#endif
