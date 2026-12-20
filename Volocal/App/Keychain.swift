import Foundation
import Security

/// Minimal generic-password Keychain wrapper (A06). Secrets (the remote API key) live here and never in
/// `settings.json`. `service` is injectable so tests use their own namespace.
struct Keychain: Sendable {
    enum KeychainError: Error, Equatable { case status(OSStatus) }

    let service: String
    /// Optional access group. Production leaves it nil; tests name a group the app is not entitled to so the
    /// Security framework returns a real failure status (errSecMissingEntitlement) for the read-failure path.
    var accessGroup: String? = nil

    static var app: Keychain {
        #if DEBUG
        // `-VolocalKeychainFail 1`: the app Keychain names an access group it is not entitled to, so every
        // read fails with a real Security status (proves the in-app failed-read path on the device).
        if UserDefaults.standard.bool(forKey: "VolocalKeychainFail") {
            return Keychain(service: "com.threadedstack.volocal", accessGroup: "ZZZZZZZZZZ.com.invalid.volocal")
        }
        #endif
        return Keychain(service: "com.threadedstack.volocal")
    }

    private func query(_ account: String) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account]
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    /// Stores `value` (an empty string deletes the item).
    func set(_ value: String, account: String) throws {
        guard !value.isEmpty else { try delete(account: account); return }
        let data = Data(value.utf8)
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError.status(status) }
        var add = query(account)
        add[kSecValueData as String] = data
        // Readable after the first unlock so a background-launched app can still reach its remote.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
    }

    /// Reads the secret. Returns nil only when the item does not exist; any other Security failure throws,
    /// so a failed read is never mistaken for "no key".
    func get(account: String) throws -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        guard let data = out as? Data, let s = String(data: data, encoding: .utf8) else { throw KeychainError.status(errSecDecode) }
        return s
    }

    func delete(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }
}
