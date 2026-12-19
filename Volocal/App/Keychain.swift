import Foundation
import Security

/// Minimal generic-password Keychain wrapper (A06). Secrets (the remote API key) live here and never in
/// `settings.json`. `service` is injectable so tests use their own namespace.
struct Keychain: Sendable {
    enum KeychainError: Error, Equatable { case status(OSStatus) }

    let service: String

    static let app = Keychain(service: "com.threadedstack.volocal")

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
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

    func get(account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func delete(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }
}
