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

    public func loadCredentials() throws -> Credentials? {
        guard let item = try read(service: credentialsService, wantsAccount: true),
              let email = item.account
        else { return nil }
        return Credentials(email: email, password: String(decoding: item.data, as: UTF8.self))
    }

    public func saveCredentials(_ credentials: Credentials) throws {
        try write(
            service: credentialsService,
            account: credentials.email,
            data: Data(credentials.password.utf8)
        )
    }

    public func clearCredentials() throws {
        try delete(service: credentialsService)
    }

    public func loadToken() throws -> String? {
        guard let item = try read(service: tokenService, wantsAccount: false) else { return nil }
        return String(decoding: item.data, as: UTF8.self)
    }

    public func saveToken(_ token: String) throws {
        try write(service: tokenService, account: "token", data: Data(token.utf8))
    }

    public func clearToken() throws {
        try delete(service: tokenService)
    }

    private func read(service: String, wantsAccount: Bool) throws -> (account: String?, data: Data)? {
        if let item = try copy(service: service, wantsAccount: wantsAccount, legacy: false) {
            return item
        }
        #if os(macOS)
        return try migrateLegacyItem(service: service)
        #else
        return nil
        #endif
    }

    private func write(service: String, account: String, data: Data) throws {
        try add(service: service, account: account, data: data)
        #if os(macOS)
        removeLegacyItem(service: service)
        #endif
    }

    private func add(service: String, account: String, data: Data) throws {
        try deleteItem(service: service, legacy: false)
        var attributes = baseQuery(service: service, legacy: false)
        attributes[kSecAttrAccount as String] = account
        attributes[kSecValueData as String] = data
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    private func delete(service: String) throws {
        try deleteItem(service: service, legacy: false)
        #if os(macOS)
        if legacyItemExists(service: service) {
            try deleteItem(service: service, legacy: true)
        }
        #endif
    }

    private func baseQuery(service: String, legacy: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: !legacy,
        ]
    }

    private func copy(service: String, wantsAccount: Bool, legacy: Bool) throws -> (account: String?, data: Data)? {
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
        return (wantsAccount ? dict[kSecAttrAccount as String] as? String : nil, data)
    }

    private func deleteItem(service: String, legacy: Bool) throws {
        let status = SecItemDelete(baseQuery(service: service, legacy: legacy) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }

    #if os(macOS)
    /// Mac builds before team signing kept items in the file-based login keychain, whose ACL names a
    /// binary hash, so reading one may prompt once. The legacy copy stays so an older build still finds it.
    private func migrateLegacyItem(service: String) throws -> (account: String?, data: Data)? {
        guard legacyItemExists(service: service),
              let item = try copy(service: service, wantsAccount: true, legacy: true)
        else { return nil }
        do {
            try add(service: service, account: item.account ?? "", data: item.data)
        } catch {
            logDiagnostic("migrateKeychainItem", error)
        }
        return item
    }

    /// Asks for attributes only, which never triggers a Keychain password prompt.
    private func legacyItemExists(service: String) -> Bool {
        var query = baseQuery(service: service, legacy: true)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    private func removeLegacyItem(service: String) {
        guard legacyItemExists(service: service) else { return }
        do {
            try deleteItem(service: service, legacy: true)
        } catch {
            logDiagnostic("removeLegacyKeychainItem", error)
        }
    }
    #endif
}
#endif
