import Foundation
import Security

public struct SecretError: Error, Equatable, CustomStringConvertible {
    public let status: OSStatus

    public init(_ status: OSStatus) { self.status = status }

    public var description: String {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "unknown"
        return "Keychain error \(status): \(message)"
    }
}

/// Where the ntfy topic and token live. They are secrets: on a public server the topic lets
/// anyone read your pushes, and the token lets anyone post as you.
public protocol SecretStore: Sendable {
    func read(_ account: String) throws(SecretError) -> String?
    func write(_ value: String, for account: String) throws(SecretError)
    func delete(_ account: String) throws(SecretError)
}

/// The login keychain. Unlike a file, an item here cannot be read silently by other programs
/// running as you: macOS asks first, unless the program is Nudge Lamp itself.
///
/// Nudge Lamp is signed ad hoc, so each update has a new code signature, and macOS asks once
/// after an update whether the new copy may read the item. Choose Always Allow.
public struct KeychainStore: SecretStore {
    public let service: String

    public static let ntfy = KeychainStore(service: "io.github.yoshimoriryu.nudgelamp.ntfy")

    public init(service: String) { self.service = service }

    private func base(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func read(_ account: String) throws(SecretError) -> String? {
        var query = base(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw SecretError(status) }
        return String(data: data, encoding: .utf8)
    }

    public func write(_ value: String, for account: String) throws(SecretError) {
        let data = Data(value.utf8)
        let update = SecItemUpdate(base(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw SecretError(update) }
        var item = base(account)
        item[kSecValueData as String] = data
        item[kSecAttrLabel as String] = "Nudge Lamp ntfy \(account)"
        item[kSecAttrSynchronizable as String] = false
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw SecretError(status) }
    }

    public func delete(_ account: String) throws(SecretError) {
        let status = SecItemDelete(base(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretError(status) }
    }
}
