import Foundation

/// A login per Sugarbar account, in a JSON file readable only by the server's user.
/// Kept out of Postgres so database dumps and backups never carry it.
public struct CredentialsFile<Login: Codable & Sendable>: Sendable {
    public let path: String
    let service: String

    public init(path: String, service: String) {
        self.path = path
        self.service = service
    }

    private struct Contents: Codable {
        var accounts: [String: Login] = [:]
    }

    public func load() throws -> [String: Login] {
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        do {
            return try JSONDecoder().decode(Contents.self, from: Data(contentsOf: URL(fileURLWithPath: path))).accounts
        } catch {
            throw ConfigurationError.invalid("cannot read the \(service) credentials file at \(path)")
        }
    }

    public func set(account: String, credentials: Login?) throws {
        var contents = Contents(accounts: try load())
        contents.accounts[account] = credentials
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(
            atPath: temporary.path,
            contents: try JSONEncoder().encode(contents),
            attributes: [.posixPermissions: 0o600]
        ) else { throw ConfigurationError.invalid("cannot write \(path)") }
        if FileManager.default.fileExists(atPath: path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }
}

public typealias GlookoCredentialsFile = CredentialsFile<GlookoCredentials>
public typealias LibreCredentialsFile = CredentialsFile<LibreCredentials>

extension CredentialsFile where Login == GlookoCredentials {
    public init(path: String) { self.init(path: path, service: "Glooko") }
}

extension CredentialsFile where Login == LibreCredentials {
    public init(path: String) { self.init(path: path, service: "LibreLinkUp") }
}

/// The LibreLinkUp follower login; `patientId` picks a connection when it follows more than one.
public struct LibreCredentials: Codable, Equatable, Sendable {
    public var email: String
    public var password: String
    public var patientId: String?

    public init(email: String, password: String, patientId: String? = nil) {
        self.email = email
        self.password = password
        self.patientId = patientId
    }
}
