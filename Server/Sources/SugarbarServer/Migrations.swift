import Logging
import PostgresNIO

enum Migrations {
    static let all: [(version: Int, statements: [PostgresQuery])] = [
        (1, [
            """
            CREATE TABLE accounts (
                id bigserial PRIMARY KEY,
                name text NOT NULL UNIQUE,
                created_at timestamptz NOT NULL DEFAULT now()
            )
            """,
            """
            CREATE TABLE tokens (
                token_hash text PRIMARY KEY,
                account_id bigint NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                created_at timestamptz NOT NULL DEFAULT now()
            )
            """,
            "CREATE INDEX tokens_account_id ON tokens (account_id)",
            "CREATE SEQUENCE records_seq AS bigint",
            """
            CREATE TABLE records (
                account_id bigint NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                kind text NOT NULL,
                id text NOT NULL,
                updated_at timestamptz NOT NULL,
                deleted boolean NOT NULL,
                payload jsonb NOT NULL,
                seq bigint NOT NULL,
                PRIMARY KEY (account_id, kind, id)
            )
            """,
            "CREATE INDEX records_account_seq ON records (account_id, seq)",
            """
            CREATE TABLE readings (
                account_id bigint NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                t bigint NOT NULL,
                value double precision NOT NULL,
                trend smallint NOT NULL,
                PRIMARY KEY (account_id, t)
            )
            """,
            """
            CREATE TABLE doses (
                account_id bigint NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                id text NOT NULL,
                t bigint NOT NULL,
                payload jsonb NOT NULL,
                PRIMARY KEY (account_id, id)
            )
            """,
            "CREATE INDEX doses_account_t ON doses (account_id, t)",
        ]),
        (2, [
            """
            CREATE TABLE glooko_state (
                account_id bigint PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
                records_cursor bigint NOT NULL,
                push_from timestamptz NOT NULL,
                feed_updated_at text NOT NULL,
                feed_guid text NOT NULL,
                paused_reason text,
                paused_settings_at timestamptz,
                retry_at timestamptz,
                failures integer NOT NULL DEFAULT 0,
                summary_fingerprint text
            )
            """,
            """
            CREATE TABLE glooko_links (
                account_id bigint NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                source_kind text NOT NULL,
                source_id text NOT NULL,
                collection text NOT NULL,
                glooko_guid text NOT NULL,
                origin text NOT NULL,
                desired jsonb NOT NULL,
                desired_fingerprint text NOT NULL,
                pushed_fingerprint text,
                remote_fingerprint text,
                written boolean NOT NULL,
                status text NOT NULL,
                last_error text,
                attempts integer NOT NULL,
                next_attempt_at timestamptz NOT NULL,
                event_at timestamptz NOT NULL,
                removal_reason text,
                superseded_by text,
                echoes jsonb NOT NULL,
                status_fingerprint text,
                PRIMARY KEY (account_id, source_kind, source_id),
                UNIQUE (account_id, collection, glooko_guid)
            )
            """,
            "CREATE INDEX glooko_links_due ON glooko_links (account_id, next_attempt_at)",
        ]),
        (3, [
            "ALTER TABLE doses ADD COLUMN deleted boolean NOT NULL DEFAULT false",
        ]),
        (4, [
            """
            CREATE TABLE owner_passwords (
                account_id bigint PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
                hash text NOT NULL,
                updated_at timestamptz NOT NULL DEFAULT now()
            )
            """,
            """
            CREATE TABLE oauth_codes (
                code_hash text PRIMARY KEY,
                account_id bigint NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                client_id text NOT NULL,
                redirect_uri text NOT NULL,
                code_challenge text NOT NULL,
                expires_at timestamptz NOT NULL
            )
            """,
            """
            CREATE TABLE oauth_grants (
                id bigserial PRIMARY KEY,
                account_id bigint NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                client_id text NOT NULL,
                created_at timestamptz NOT NULL DEFAULT now()
            )
            """,
            """
            CREATE TABLE oauth_tokens (
                token_hash text PRIMARY KEY,
                grant_id bigint NOT NULL REFERENCES oauth_grants(id) ON DELETE CASCADE,
                kind text NOT NULL CHECK (kind IN ('access', 'refresh')),
                expires_at timestamptz NOT NULL,
                used_at timestamptz
            )
            """,
            "CREATE INDEX oauth_tokens_grant ON oauth_tokens (grant_id)",
        ]),
        (5, [
            """
            CREATE TABLE rate_limits (
                key text NOT NULL,
                window_start timestamptz NOT NULL,
                count integer NOT NULL,
                PRIMARY KEY (key, window_start)
            )
            """,
        ]),
        (6, [
            "ALTER TABLE oauth_codes ADD COLUMN grant_id bigint REFERENCES oauth_grants(id) ON DELETE CASCADE",
            "ALTER TABLE oauth_tokens ADD COLUMN successor_nonce text",
            """
            CREATE TABLE login_failures (
                key text PRIMARY KEY,
                failures integer NOT NULL,
                last_at timestamptz NOT NULL
            )
            """,
        ]),
        (7, [
            "ALTER TABLE glooko_state ADD COLUMN history_cursor timestamptz",
            "ALTER TABLE glooko_state ADD COLUMN history_reread_at timestamptz",
            "ALTER TABLE glooko_state ADD COLUMN history_zone text",
        ]),
        (8, [
            """
            CREATE TABLE push_devices (
                account_id bigint NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                token text NOT NULL,
                environment text NOT NULL,
                platform text NOT NULL,
                created_at timestamptz NOT NULL DEFAULT now(),
                updated_at timestamptz NOT NULL DEFAULT now(),
                last_sent_at timestamptz,
                last_error text,
                PRIMARY KEY (account_id, token)
            )
            """,
            """
            CREATE TABLE alert_state (
                account_id bigint PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
                state jsonb NOT NULL,
                sensor_activation timestamptz,
                last_graph_at timestamptz,
                failures integer NOT NULL DEFAULT 0,
                retry_at timestamptz,
                last_error text,
                status_fingerprint text,
                status_written_at timestamptz
            )
            """,
        ]),
        (9, [
            """
            CREATE TABLE live_activities (
                account_id bigint NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
                device_id text NOT NULL,
                environment text NOT NULL,
                frequent_updates boolean NOT NULL,
                start_token text,
                may_start boolean NOT NULL,
                activity_id text,
                update_token text,
                started_at timestamptz,
                start_sent_at timestamptz,
                sent_fingerprint text,
                sent_look text,
                urgent_at timestamptz,
                last_error text,
                updated_at timestamptz NOT NULL DEFAULT now(),
                PRIMARY KEY (account_id, device_id)
            )
            """,
        ]),
    ]

    /// Applies pending migrations in one transaction; the advisory lock lets several
    /// instances start against the same database at once.
    static func run(on client: PostgresClient, logger: Logger) async throws {
        try await client.withTransaction(logger: logger) { connection in
            try await connection.query("SELECT pg_advisory_xact_lock(0, 0)", logger: logger)
            try await connection.query(
                """
                CREATE TABLE IF NOT EXISTS schema_migrations (
                    version integer PRIMARY KEY,
                    applied_at timestamptz NOT NULL DEFAULT now()
                )
                """,
                logger: logger
            )
            var applied = Set<Int>()
            for try await version in try await connection.query(
                "SELECT version FROM schema_migrations", logger: logger
            ).decode(Int.self) {
                applied.insert(version)
            }
            for migration in all where !applied.contains(migration.version) {
                for statement in migration.statements {
                    try await connection.query(statement, logger: logger)
                }
                try await connection.query(
                    "INSERT INTO schema_migrations (version) VALUES (\(migration.version))",
                    logger: logger
                )
                logger.info("applied migration", metadata: ["version": "\(migration.version)"])
            }
        }
    }
}
