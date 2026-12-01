import Foundation
import Logging
import PostgresNIO

/// Codes and tokens are stored only as SHA-256 hashes. A grant is one sign-in; its refresh token
/// rotates on every use, and presenting a rotated one again revokes the whole grant.
struct OAuthStore: Sendable {
    let db: PostgresClient
    let configuration: OAuthConfiguration

    struct Code: Sendable {
        let accountId: Int64
        let clientId: String
        let redirectURI: String
        let codeChallenge: String
        let expiresAt: Date
    }

    struct Tokens: Sendable {
        let accessToken: String
        let refreshToken: String
    }

    enum RefreshOutcome: Sendable {
        case rotated(Tokens)
        case invalid
    }

    func passwordHash(account: String, logger: Logger) async throws -> (accountId: Int64, hash: String)? {
        for try await row in try await db.query(
            "SELECT a.id, p.hash FROM accounts a JOIN owner_passwords p ON p.account_id = a.id WHERE a.name = \(account)",
            logger: logger
        ).decode((Int64, String).self) {
            return row
        }
        return nil
    }

    func createCode(accountId: Int64, clientId: String, redirectURI: String, codeChallenge: String, logger: Logger) async throws -> String {
        let code = SugarbarServer.Tokens.generate(prefix: "sbc_")
        let expiresAt = Date().addingTimeInterval(configuration.codeLifetime)
        try await db.query("DELETE FROM oauth_codes WHERE expires_at < now()", logger: logger)
        try await db.query(
            """
            INSERT INTO oauth_codes (code_hash, account_id, client_id, redirect_uri, code_challenge, expires_at)
            VALUES (\(SugarbarServer.Tokens.hash(code)), \(accountId), \(clientId), \(redirectURI), \(codeChallenge), \(expiresAt))
            """,
            logger: logger
        )
        return code
    }

    /// Single use: the row is deleted as it is read.
    func takeCode(_ code: String, logger: Logger) async throws -> Code? {
        for try await (accountId, clientId, redirectURI, challenge, expiresAt) in try await db.query(
            """
            DELETE FROM oauth_codes WHERE code_hash = \(SugarbarServer.Tokens.hash(code))
            RETURNING account_id, client_id, redirect_uri, code_challenge, expires_at
            """,
            logger: logger
        ).decode((Int64, String, String, String, Date).self) {
            return Code(accountId: accountId, clientId: clientId, redirectURI: redirectURI, codeChallenge: challenge, expiresAt: expiresAt)
        }
        return nil
    }

    func createGrant(accountId: Int64, clientId: String, logger: Logger) async throws -> Tokens {
        try await db.withTransaction(logger: logger) { connection in
            var grantId: Int64?
            for try await id in try await connection.query(
                "INSERT INTO oauth_grants (account_id, client_id) VALUES (\(accountId), \(clientId)) RETURNING id",
                logger: logger
            ).decode(Int64.self) {
                grantId = id
            }
            return try await issue(grantId: grantId!, on: connection, logger: logger)
        }
    }

    func refresh(_ refreshToken: String, clientId: String, logger: Logger) async throws -> RefreshOutcome {
        try await db.withTransaction(logger: logger) { connection in
            let hash = SugarbarServer.Tokens.hash(refreshToken)
            var found: (grantId: Int64, grantClient: String, expiresAt: Date, used: Bool)?
            for try await row in try await connection.query(
                """
                SELECT t.grant_id, g.client_id, t.expires_at, t.used_at IS NOT NULL
                FROM oauth_tokens t JOIN oauth_grants g ON g.id = t.grant_id
                WHERE t.token_hash = \(hash) AND t.kind = 'refresh'
                FOR UPDATE OF t
                """,
                logger: logger
            ).decode((Int64, String, Date, Bool).self) {
                found = row
            }
            guard let found else { return .invalid }
            if found.used {
                try await connection.query("DELETE FROM oauth_grants WHERE id = \(found.grantId)", logger: logger)
                logger.warning("refresh token reused; grant revoked", metadata: ["grant": "\(found.grantId)"])
                return .invalid
            }
            guard found.grantClient == clientId, found.expiresAt > Date() else { return .invalid }
            try await connection.query("UPDATE oauth_tokens SET used_at = now() WHERE token_hash = \(hash)", logger: logger)
            try await connection.query(
                "DELETE FROM oauth_tokens WHERE grant_id = \(found.grantId) AND expires_at < now()",
                logger: logger
            )
            return .rotated(try await issue(grantId: found.grantId, on: connection, logger: logger))
        }
    }

    /// The account an unexpired access token belongs to.
    func account(forAccessToken token: String, logger: Logger) async throws -> Int64? {
        for try await id in try await db.query(
            """
            SELECT g.account_id FROM oauth_tokens t JOIN oauth_grants g ON g.id = t.grant_id
            WHERE t.token_hash = \(SugarbarServer.Tokens.hash(token)) AND t.kind = 'access' AND t.expires_at > now()
            """,
            logger: logger
        ).decode(Int64.self) {
            return id
        }
        return nil
    }

    private func issue(grantId: Int64, on connection: PostgresConnection, logger: Logger) async throws -> Tokens {
        let access = SugarbarServer.Tokens.generate(prefix: "sba_")
        let refresh = SugarbarServer.Tokens.generate(prefix: "sbr_")
        let accessExpiry = Date().addingTimeInterval(configuration.accessTokenLifetime)
        let refreshExpiry = Date().addingTimeInterval(configuration.refreshTokenLifetime)
        try await connection.query(
            """
            INSERT INTO oauth_tokens (token_hash, grant_id, kind, expires_at) VALUES
            (\(SugarbarServer.Tokens.hash(access)), \(grantId), 'access', \(accessExpiry)),
            (\(SugarbarServer.Tokens.hash(refresh)), \(grantId), 'refresh', \(refreshExpiry))
            """,
            logger: logger
        )
        try await connection.query(
            """
            DELETE FROM oauth_grants g WHERE NOT EXISTS (
                SELECT 1 FROM oauth_tokens t WHERE t.grant_id = g.id AND t.kind = 'refresh' AND t.used_at IS NULL AND t.expires_at > now()
            )
            """,
            logger: logger
        )
        return Tokens(accessToken: access, refreshToken: refresh)
    }
}
