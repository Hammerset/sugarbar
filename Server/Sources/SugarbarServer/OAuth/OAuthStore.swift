import Crypto
import Foundation
import Logging
import PostgresNIO

/// Codes and tokens are stored only as SHA-256 hashes. A grant is one sign-in; its refresh token
/// rotates on every use, and presenting a rotated one again revokes the whole grant, except for
/// a retry within the grace window.
struct OAuthStore: Sendable {
    let db: PostgresClient
    let configuration: OAuthConfiguration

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
        try await db.query("DELETE FROM oauth_codes WHERE expires_at < now() - interval '1 day'", logger: logger)
        try await db.query(
            """
            INSERT INTO oauth_codes (code_hash, account_id, client_id, redirect_uri, code_challenge, expires_at)
            VALUES (\(SugarbarServer.Tokens.hash(code)), \(accountId), \(clientId), \(redirectURI), \(codeChallenge), \(expiresAt))
            """,
            logger: logger
        )
        return code
    }

    struct CodeExchange: Sendable {
        let code: String
        let clientId: String
        let redirectURI: String
        let verifier: String
    }

    /// Single use. A used code stays behind pointing at its grant, so presenting it again revokes
    /// the tokens it gave; a code that fails a check is spent too.
    func exchange(_ request: CodeExchange, logger: Logger) async throws -> (accountId: Int64, tokens: Tokens)? {
        try await db.withTransaction(logger: logger) { connection in
            let hash = SugarbarServer.Tokens.hash(request.code)
            var found: (accountId: Int64, clientId: String, redirectURI: String, challenge: String, live: Bool, grantId: Int64?)?
            for try await row in try await connection.query(
                """
                SELECT account_id, client_id, redirect_uri, code_challenge, expires_at > now(), grant_id
                FROM oauth_codes WHERE code_hash = \(hash) FOR UPDATE
                """,
                logger: logger
            ).decode((Int64, String, String, String, Bool, Int64?).self) {
                found = row
            }
            guard let found else { return nil }
            if let grantId = found.grantId {
                try await connection.query("DELETE FROM oauth_grants WHERE id = \(grantId)", logger: logger)
                logger.warning("authorization code replayed; grant revoked", metadata: ["grant": "\(grantId)"])
                return nil
            }
            guard found.live, found.clientId == request.clientId, found.redirectURI == request.redirectURI,
                  OAuthRoutes.verifies(verifier: request.verifier, challenge: found.challenge)
            else {
                try await connection.query("DELETE FROM oauth_codes WHERE code_hash = \(hash)", logger: logger)
                return nil
            }
            var grantId: Int64?
            for try await id in try await connection.query(
                "INSERT INTO oauth_grants (account_id, client_id) VALUES (\(found.accountId), \(found.clientId)) RETURNING id",
                logger: logger
            ).decode(Int64.self) {
                grantId = id
            }
            try await connection.query("UPDATE oauth_codes SET grant_id = \(grantId!) WHERE code_hash = \(hash)", logger: logger)
            let tokens = Tokens(accessToken: SugarbarServer.Tokens.generate(prefix: "sba_"), refreshToken: SugarbarServer.Tokens.generate(prefix: "sbr_"))
            try await issue(tokens, grantId: grantId!, on: connection, logger: logger)
            return (found.accountId, tokens)
        }
    }

    func refresh(_ refreshToken: String, clientId: String, logger: Logger) async throws -> RefreshOutcome {
        try await db.withTransaction(logger: logger) { connection in
            let hash = SugarbarServer.Tokens.hash(refreshToken)
            var found: (grantId: Int64, grantClient: String, live: Bool, usedSecondsAgo: Double?, successorNonce: String?)?
            for try await row in try await connection.query(
                """
                SELECT t.grant_id, g.client_id, t.expires_at > now(), EXTRACT(EPOCH FROM now() - t.used_at)::float8, t.successor_nonce
                FROM oauth_tokens t JOIN oauth_grants g ON g.id = t.grant_id
                WHERE t.token_hash = \(hash) AND t.kind = 'refresh'
                FOR UPDATE OF t
                """,
                logger: logger
            ).decode((Int64, String, Bool, Double?, String?).self) {
                found = row
            }
            guard let found else { return .invalid }
            if let usedSecondsAgo = found.usedSecondsAgo {
                if usedSecondsAgo <= configuration.refreshGraceWindow, found.grantClient == clientId, let nonce = found.successorNonce {
                    let successor = Self.successor(of: refreshToken, nonce: nonce)
                    if try await isUnusedRefreshToken(successor.refreshToken, on: connection, logger: logger) { return .rotated(successor) }
                }
                try await connection.query("DELETE FROM oauth_grants WHERE id = \(found.grantId)", logger: logger)
                logger.warning("refresh token reused; grant revoked", metadata: ["grant": "\(found.grantId)"])
                return .invalid
            }
            guard found.grantClient == clientId, found.live else { return .invalid }
            let nonce = SugarbarServer.Tokens.generate(prefix: "")
            try await connection.query("UPDATE oauth_tokens SET used_at = now(), successor_nonce = \(nonce) WHERE token_hash = \(hash)", logger: logger)
            try await connection.query(
                "DELETE FROM oauth_tokens WHERE grant_id = \(found.grantId) AND expires_at < now()",
                logger: logger
            )
            let successor = Self.successor(of: refreshToken, nonce: nonce)
            try await issue(successor, grantId: found.grantId, on: connection, logger: logger)
            return .rotated(successor)
        }
    }

    /// The pair a refresh token rotates into follows from the token and a nonce kept beside its hash,
    /// so a retried refresh can be answered with the same pair without storing any token.
    static func successor(of refreshToken: String, nonce: String) -> Tokens {
        func derive(_ prefix: String) -> String {
            let code = HMAC<SHA256>.authenticationCode(for: Data((prefix + refreshToken).utf8), using: SymmetricKey(data: Data(nonce.utf8)))
            return prefix + code.map { String(format: "%02x", $0) }.joined()
        }
        return Tokens(accessToken: derive("sba_"), refreshToken: derive("sbr_"))
    }

    private func isUnusedRefreshToken(_ token: String, on connection: PostgresConnection, logger: Logger) async throws -> Bool {
        for try await unused in try await connection.query(
            "SELECT used_at IS NULL FROM oauth_tokens WHERE token_hash = \(SugarbarServer.Tokens.hash(token)) AND kind = 'refresh'",
            logger: logger
        ).decode(Bool.self) {
            return unused
        }
        return false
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

    private func issue(_ tokens: Tokens, grantId: Int64, on connection: PostgresConnection, logger: Logger) async throws {
        let accessExpiry = Date().addingTimeInterval(configuration.accessTokenLifetime)
        let refreshExpiry = Date().addingTimeInterval(configuration.refreshTokenLifetime)
        try await connection.query(
            """
            INSERT INTO oauth_tokens (token_hash, grant_id, kind, expires_at) VALUES
            (\(SugarbarServer.Tokens.hash(tokens.accessToken)), \(grantId), 'access', \(accessExpiry)),
            (\(SugarbarServer.Tokens.hash(tokens.refreshToken)), \(grantId), 'refresh', \(refreshExpiry))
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
    }
}
