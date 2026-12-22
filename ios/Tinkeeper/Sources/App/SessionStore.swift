import Foundation
import Security

/// The session in the Keychain, and which server it belongs to in the settings.
struct SessionStore {
    var keychain: any SecretStore = Keychain(service: "Tinkeeper.Session")
    var defaults = UserDefaults.standard

    /// The server last signed in to. Stays after signing out, to offer it again.
    var server: URL? { defaults.string(forKey: Self.serverKey).flatMap { URL(string: $0) } }

    func session(for server: URL) throws -> Session? {
        try keychain.read(server.absoluteString).map { try JSONDecoder.tinkeeper.decode(Session.self, from: $0) }
    }

    func save(_ session: Session, for server: URL) throws {
        try keychain.write(JSONEncoder.tinkeeper.encode(session), for: server.absoluteString)
        defaults.set(server.absoluteString, forKey: Self.serverKey)
    }

    func removeSession(for server: URL) throws {
        try keychain.delete(server.absoluteString)
    }

    // Not "server", which is a launch argument and would hide the stored value.
    private static let serverKey = "signedInServer"
}

protocol SecretStore {
    func read(_ account: String) throws -> Data?
    func write(_ data: Data, for account: String) throws
    func delete(_ account: String) throws
}

struct KeychainError: LocalizedError, Equatable {
    let status: OSStatus
    var errorDescription: String? { "The session could not be kept in the Keychain (\(status))." }
}

/// Readable on this device only, after it was unlocked once. Never in backups or iCloud.
struct Keychain: SecretStore {
    let service: String

    func read(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return result as? Data
    }

    func write(_ data: Data, for account: String) throws {
        let attributes: [CFString: Any] = [
            kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query(account).merging(attributes) { $1 }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func delete(_ account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }

    private func query(_ account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }
}
