import Foundation
import Logging
import PostgresNIO

public enum AdminCommand {
    case createAccount(name: String)
    case createToken(account: String)
    case listAccounts
    case revokeTokens(account: String)
    case setGlooko(account: String, email: String, password: String)
    case removeGlooko(account: String)
    case resendGlooko(account: String, ids: [String])
    case setOwnerPassword(account: String, password: String)
    case setLibreLinkUp(account: String, email: String, patientId: String?, password: String)
    case removeLibreLinkUp(account: String)
    case revokeOAuth(account: String)

    public static let usage = """
        usage: sugarbar-server [serve]
               sugarbar-server create-account <name>   create an account and print its token
               sugarbar-server create-token <name>     print a new extra token for an account
               sugarbar-server list-accounts
               sugarbar-server revoke-token <name>     revoke every token of an account
               sugarbar-server set-glooko <name> <email>   store the Glooko login for an account (password on stdin)
               sugarbar-server remove-glooko <name>    forget the Glooko login of an account
               sugarbar-server resend-glooko <name> <record-id>...   send these Meals or manual Doses to Glooko again, even older ones
               sugarbar-server set-librelinkup <name> <email> [patient-id]   store the LibreLinkUp follower login for server alerts (password on stdin)
               sugarbar-server remove-librelinkup <name>   forget the LibreLinkUp login of an account
               sugarbar-server set-owner-password <name>   set the password for Claude connector sign-in (on stdin)
               sugarbar-server revoke-oauth <name>     sign out every Claude connector of an account
        """

    public init?(arguments: [String]) {
        switch (arguments.first, arguments.count) {
        case ("create-account", 2): self = .createAccount(name: arguments[1])
        case ("create-token", 2): self = .createToken(account: arguments[1])
        case ("list-accounts", 1): self = .listAccounts
        case ("revoke-token", 2): self = .revokeTokens(account: arguments[1])
        case ("remove-glooko", 2): self = .removeGlooko(account: arguments[1])
        case ("remove-librelinkup", 2): self = .removeLibreLinkUp(account: arguments[1])
        case ("revoke-oauth", 2): self = .revokeOAuth(account: arguments[1])
        case ("resend-glooko", 3...): self = .resendGlooko(account: arguments[1], ids: Array(arguments.dropFirst(2)))
        default: return nil
        }
    }

    /// Passwords come from stdin, so they never appear in shell history or `ps`.
    public init?(arguments: [String], readPassword: () -> String?) {
        switch (arguments.first, arguments.count) {
        case ("set-glooko", 3):
            guard let password = readPassword()?.trimmingCharacters(in: .newlines), !password.isEmpty else { return nil }
            self = .setGlooko(account: arguments[1], email: arguments[2], password: password)
        case ("set-librelinkup", 3...4):
            guard let password = readPassword()?.trimmingCharacters(in: .newlines), !password.isEmpty else { return nil }
            self = .setLibreLinkUp(account: arguments[1], email: arguments[2], patientId: arguments.count == 4 ? arguments[3] : nil, password: password)
        case ("set-owner-password", 2):
            guard let password = readPassword()?.trimmingCharacters(in: .newlines), !password.isEmpty else { return nil }
            self = .setOwnerPassword(account: arguments[1], password: password)
        default:
            self.init(arguments: arguments)
        }
    }

    /// Runs against `DATABASE_URL`, applying migrations first, and returns what to print.
    public func run(_ configuration: ServerConfiguration, logger: Logger) async throws -> String {
        let db = PostgresClient(configuration: try postgresConfiguration(url: configuration.databaseURL), backgroundLogger: logger)
        return try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await db.run() }
            defer { group.cancelAll() }
            try await Migrations.run(on: db, logger: logger)
            return try await execute(db: db, configuration: configuration, logger: logger)
        }
    }

    private func execute(db: PostgresClient, configuration: ServerConfiguration, logger: Logger) async throws -> String {
        switch self {
        case .createAccount(let name):
            return try await db.withTransaction(logger: logger) { connection in
                var accountId: Int64?
                for try await id in try await connection.query(
                    "INSERT INTO accounts (name) VALUES (\(name)) ON CONFLICT (name) DO NOTHING RETURNING id",
                    logger: logger
                ).decode(Int64.self) {
                    accountId = id
                }
                guard let accountId else { throw ConfigurationError.invalid("account \(name) already exists") }
                let token = Tokens.generate()
                try await connection.query(
                    "INSERT INTO tokens (token_hash, account_id) VALUES (\(Tokens.hash(token)), \(accountId))",
                    logger: logger
                )
                return Self.tokenMessage(account: name, token: token)
            }
        case .createToken(let name):
            let accountId = try await Self.accountId(name, db: db, logger: logger)
            let token = Tokens.generate()
            try await db.query("INSERT INTO tokens (token_hash, account_id) VALUES (\(Tokens.hash(token)), \(accountId))", logger: logger)
            return Self.tokenMessage(account: name, token: token)
        case .listAccounts:
            var lines = ["id\tname\ttokens\tcreated_at"]
            for try await (id, name, tokens, created) in try await db.query(
                """
                SELECT a.id, a.name, count(t.token_hash), a.created_at
                FROM accounts a LEFT JOIN tokens t ON t.account_id = a.id
                GROUP BY a.id ORDER BY a.id
                """,
                logger: logger
            ).decode((Int64, String, Int64, Date).self) {
                lines.append("\(id)\t\(name)\t\(tokens)\t\(Timestamps.format(created))")
            }
            return lines.joined(separator: "\n")
        case .revokeTokens(let name):
            let accountId = try await Self.accountId(name, db: db, logger: logger)
            var revoked = 0
            for try await _ in try await db.query(
                "DELETE FROM tokens WHERE account_id = \(accountId) RETURNING 1", logger: logger
            ).decode(Int32.self) {
                revoked += 1
            }
            return "revoked \(revoked) token(s) of \(name)"
        case .setGlooko(let name, let email, let password):
            let accountId = try await Self.accountId(name, db: db, logger: logger)
            try Self.credentialsFile(configuration).set(account: name, credentials: GlookoCredentials(email: email, password: password))
            try await db.withTransaction(logger: logger) { connection in
                try await GlookoBridge.waitForLock(accountId: accountId, on: connection, logger: logger)
                try await connection.query(
                    "UPDATE glooko_state SET paused_reason = NULL, paused_settings_at = NULL, retry_at = NULL, failures = 0 WHERE account_id = \(accountId)",
                    logger: logger
                )
            }
            return "stored the Glooko login for \(name); turn on Send to Glooko in the app to start"
        case .removeGlooko(let name):
            try Self.credentialsFile(configuration).set(account: name, credentials: nil)
            return "removed the Glooko login of \(name)"
        case .resendGlooko(let name, let ids):
            let accountId = try await Self.accountId(name, db: db, logger: logger)
            let lines = try await db.withTransaction(logger: logger) { connection in
                try await GlookoBridge.waitForLock(accountId: accountId, on: connection, logger: logger)
                return try await GlookoBridge.resend(accountId: accountId, sourceIds: ids, on: connection, logger: logger)
            }
            return (lines + ["the bridge sends them on its next tick"]).joined(separator: "\n")
        case .setLibreLinkUp(let name, let email, let patientId, let password):
            _ = try await Self.accountId(name, db: db, logger: logger)
            try Self.libreFile(configuration).set(account: name, credentials: LibreCredentials(email: email, password: password, patientId: patientId))
            try await db.query("UPDATE alert_state SET retry_at = NULL, failures = 0, last_error = NULL WHERE account_id = (SELECT id FROM accounts WHERE name = \(name))", logger: logger)
            return "stored the LibreLinkUp login for \(name); the server polls it on its next alert run"
        case .removeLibreLinkUp(let name):
            try Self.libreFile(configuration).set(account: name, credentials: nil)
            return "removed the LibreLinkUp login of \(name)"
        case .setOwnerPassword(let name, let password):
            guard password.count >= OwnerPassword.minimumLength else {
                throw ConfigurationError.invalid("the password needs at least \(OwnerPassword.minimumLength) characters")
            }
            let accountId = try await Self.accountId(name, db: db, logger: logger)
            let hash = try OwnerPassword.hash(password)
            try await db.query(
                """
                INSERT INTO owner_passwords (account_id, hash) VALUES (\(accountId), \(hash))
                ON CONFLICT (account_id) DO UPDATE SET hash = excluded.hash, updated_at = now()
                """,
                logger: logger
            )
            return "stored the connector sign-in password for \(name); existing sign-ins stay valid (revoke-oauth ends them)"
        case .revokeOAuth(let name):
            let accountId = try await Self.accountId(name, db: db, logger: logger)
            var revoked = 0
            for try await _ in try await db.query(
                "DELETE FROM oauth_grants WHERE account_id = \(accountId) RETURNING 1", logger: logger
            ).decode(Int32.self) {
                revoked += 1
            }
            try await db.query("DELETE FROM oauth_codes WHERE account_id = \(accountId)", logger: logger)
            return "revoked \(revoked) connector sign-in(s) of \(name)"
        }
    }

    private static func accountId(_ name: String, db: PostgresClient, logger: Logger) async throws -> Int64 {
        for try await id in try await db.query("SELECT id FROM accounts WHERE name = \(name)", logger: logger).decode(Int64.self) {
            return id
        }
        throw ConfigurationError.invalid("no account named \(name)")
    }

    private static func credentialsFile(_ configuration: ServerConfiguration) throws -> GlookoCredentialsFile {
        guard let path = configuration.glooko.credentialsFile else { throw ConfigurationError.missing("GLOOKO_CREDENTIALS_FILE") }
        return GlookoCredentialsFile(path: path)
    }

    private static func libreFile(_ configuration: ServerConfiguration) throws -> LibreCredentialsFile {
        guard let path = configuration.libreCredentialsFile else { throw ConfigurationError.missing("LIBRE_CREDENTIALS_FILE") }
        return LibreCredentialsFile(path: path)
    }

    private static func tokenMessage(account: String, token: String) -> String {
        "token for \(account) (shown once, store it now):\n\(token)"
    }
}
