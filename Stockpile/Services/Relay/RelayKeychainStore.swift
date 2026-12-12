import Foundation
import Security

enum RelaySecretKey: String, CaseIterable, Sendable {
    case relayAuthToken
    case pairingToken
    case ntfyAuthToken
    case apnsDeviceToken
}

protocol RelaySecretStorage: Sendable {
    func save(_ value: String, for key: RelaySecretKey)
    func read(for key: RelaySecretKey) -> String?
    func delete(for key: RelaySecretKey)
    func deleteAll()
}

final class RelayKeychainStore: RelaySecretStorage, @unchecked Sendable {
    static let shared = RelayKeychainStore()

    private let service: String
    private let lock = NSLock()

    init(service: String = RelayKeychainStore.defaultServiceName) {
        self.service = service
    }

    private static var defaultServiceName: String {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.stockpile-manager.app"
        return "\(bundleID).relay"
    }

    func save(_ value: String, for key: RelaySecretKey) {
        lock.lock()
        defer { lock.unlock() }

        guard let data = value.data(using: .utf8) else { return }

        let query = baseQuery(for: key)
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    func read(for key: RelaySecretKey) -> String? {
        lock.lock()
        defer { lock.unlock() }

        var query = baseQuery(for: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func delete(for key: RelaySecretKey) {
        lock.lock()
        defer { lock.unlock() }

        let query = baseQuery(for: key)
        _ = SecItemDelete(query as CFDictionary)
    }

    func deleteAll() {
        for key in RelaySecretKey.allCases {
            delete(for: key)
        }
    }

    private func baseQuery(for key: RelaySecretKey) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.rawValue,
        ]
    }
}

final class InMemoryRelaySecretStore: RelaySecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RelaySecretKey: String]

    init(initialValues: [RelaySecretKey: String] = [:]) {
        self.storage = initialValues
    }

    func save(_ value: String, for key: RelaySecretKey) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = value
    }

    func read(for key: RelaySecretKey) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    func delete(for key: RelaySecretKey) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }

    func deleteAll() {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll()
    }
}
