#if canImport(Security)
import Foundation
import Security

public struct KeychainError: Error, Equatable, Sendable {
    public let status: OSStatus
}

public final class KeychainStore: CredentialStore, @unchecked Sendable {
    private let credentialsService: String
    private let tokenService: String

    public init(servicePrefix: String = "no.ignite.sugarbar") {
        credentialsService = "\(servicePrefix).credentials"
        tokenService = "\(servicePrefix).token"
    }

    /// One lock for every instance: several stores can address the same service, and a migration
    /// racing a save could otherwise write the old value back.
    private static let lock = NSLock()

    public func loadCredentials() throws -> Credentials? {
        guard let item = try Self.lock.withLock({ try read(service: credentialsService) }),
              let email = item.account
        else { return nil }
        return Credentials(email: email, password: String(decoding: item.data, as: UTF8.self))
    }

    public func saveCredentials(_ credentials: Credentials) throws {
        try Self.lock.withLock {
            try write(service: credentialsService, account: credentials.email, data: Data(credentials.password.utf8))
        }
    }

    public func clearCredentials() throws {
        try Self.lock.withLock { try delete(service: credentialsService) }
    }

    public func loadToken() throws -> String? {
        guard let item = try Self.lock.withLock({ try read(service: tokenService) }) else { return nil }
        return String(decoding: item.data, as: UTF8.self)
    }

    public func saveToken(_ token: String) throws {
        try Self.lock.withLock { try write(service: tokenService, account: "token", data: Data(token.utf8)) }
    }

    public func clearToken() throws {
        try Self.lock.withLock { try delete(service: tokenService) }
    }

    private struct Item {
        var account: String?
        var data: Data
        var accessible: String?
    }

    private func read(service: String) throws -> (account: String?, data: Data)? {
        #if os(macOS)
        if let legacyModified = legacyModificationDate(service: service),
           modificationDate(service: service).map({ legacyModified > $0 }) ?? true {
            return try migrateLegacyItem(service: service)
        }
        #endif
        guard let item = try copy(service: service, legacy: false) else { return nil }
        if item.accessible != Self.accessible {
            do {
                try store(service: service, account: item.account ?? "", data: item.data)
            } catch {
                logDiagnostic("upgradeKeychainAccessibility", error)
            }
        }
        return (item.account, item.data)
    }

    private func write(service: String, account: String, data: Data) throws {
        try store(service: service, account: account, data: data)
        #if os(macOS)
        removeLegacyItem(service: service)
        #endif
    }

    private func delete(service: String) throws {
        try deleteItem(service: service, legacy: false)
        #if os(macOS)
        if legacyModificationDate(service: service) != nil {
            try deleteItem(service: service, legacy: true)
        }
        #endif
    }

    /// Readable while the screen is locked, so overnight polling and low alarms keep running.
    private static var accessible: String { kSecAttrAccessibleAfterFirstUnlock as String }

    private func store(service: String, account: String, data: Data) throws {
        let changes: [String: Any] = [
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: Self.accessible,
        ]
        let status = SecItemUpdate(baseQuery(service: service, legacy: false) as CFDictionary, changes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }
        let attributes = baseQuery(service: service, legacy: false).merging(changes) { $1 }
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
    }

    private func baseQuery(service: String, legacy: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: !legacy,
        ]
    }

    private func copy(service: String, legacy: Bool) throws -> Item? {
        var query = baseQuery(service: service, legacy: legacy)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        guard let dict = result as? [String: Any],
              let data = dict[kSecValueData as String] as? Data
        else { throw KeychainError(status: errSecInternalError) }
        return Item(
            account: dict[kSecAttrAccount as String] as? String,
            data: data,
            accessible: dict[kSecAttrAccessible as String] as? String
        )
    }

    /// Asks for attributes only, which never triggers a Keychain password prompt.
    private func modificationDate(service: String, legacy: Bool = false) -> Date? {
        var query = baseQuery(service: service, legacy: legacy)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let dict = result as? [String: Any]
        else { return nil }
        return dict[kSecAttrModificationDate as String] as? Date ?? .distantPast
    }

    private func deleteItem(service: String, legacy: Bool) throws {
        let status = SecItemDelete(baseQuery(service: service, legacy: legacy) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    #if os(macOS)
    private func legacyModificationDate(service: String) -> Date? {
        modificationDate(service: service, legacy: true)
    }

    /// Mac builds before team signing kept items in the file-based login keychain, whose ACL names a
    /// binary hash, so reading one may prompt. It is copied only when it is newer than the
    /// data-protection copy (first launch, or an older build signed in again), and the legacy copy
    /// stays so an older build still finds it.
    private func migrateLegacyItem(service: String) throws -> (account: String?, data: Data)? {
        guard let item = try copy(service: service, legacy: true) else { return nil }
        do {
            try store(service: service, account: item.account ?? "", data: item.data)
        } catch {
            logDiagnostic("migrateKeychainItem", error)
        }
        return (item.account, item.data)
    }

    private func removeLegacyItem(service: String) {
        guard legacyModificationDate(service: service) != nil else { return }
        do {
            try deleteItem(service: service, legacy: true)
        } catch {
            logDiagnostic("removeLegacyKeychainItem", error)
        }
    }
    #endif
}
#endif
