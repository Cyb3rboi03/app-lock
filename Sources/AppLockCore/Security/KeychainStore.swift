import Foundation
import Security

/// Abstraction for storing hardware-bound secrets so tests can inject an ephemeral store.
public protocol SecretStoreProtocol: Sendable {
    func saveSecret(_ data: Data, account: String) throws
    func loadSecret(account: String) throws -> Data?
    func deleteSecret(account: String) throws
}

/// Stores secrets in the macOS Login Keychain restricted to this Mac only (never synced to iCloud).
public final class MacOSKeychainStore: SecretStoreProtocol, @unchecked Sendable {
    private let service: String

    public init(service: String = "com.applock.vault") {
        self.service = service
    }

    public func saveSecret(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw AppLockError.keychainFailure(updateStatus, SecCopyErrorMessageString(updateStatus, nil) as String? ?? "Update failed")
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        addQuery[kSecAttrSynchronizable as String] = false

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw AppLockError.keychainFailure(addStatus, SecCopyErrorMessageString(addStatus, nil) as String? ?? "Add failed")
        }
    }

    public func loadSecret(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw AppLockError.keychainFailure(status, SecCopyErrorMessageString(status, nil) as String? ?? "Read failed")
        }
        return item as? Data
    }

    public func deleteSecret(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AppLockError.keychainFailure(status, SecCopyErrorMessageString(status, nil) as String? ?? "Delete failed")
        }
    }
}

/// Thread-safe in-memory secret store used for unit testing without touching the user's Keychain.
public final class InMemorySecretStore: SecretStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func saveSecret(_ data: Data, account: String) throws {
        lock.withLock { storage[account] = data }
    }

    public func loadSecret(account: String) throws -> Data? {
        lock.withLock { storage[account] }
    }

    public func deleteSecret(account: String) throws {
        lock.withLock { _ = storage.removeValue(forKey: account) }
    }
}
