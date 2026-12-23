import AsyncHTTPClient
import Foundation
import Hummingbird
import Logging
import PostgresNIO
import ServiceLifecycle
import SugarbarCore

public struct ServerConfiguration: Sendable {
    public var databaseURL: String
    public var host: String
    public var port: Int
    public var glooko: GlookoBridgeConfiguration
    public var oauth: OAuthConfiguration?
    /// How many proxies in front of the server append to `X-Forwarded-For`; 0 trusts the header not at all.
    public var trustedProxyHops = 0
    /// When set, the Glooko bridge runs one cycle per `POST /internal/glooko/run` carrying this
    /// bearer secret (Cloud Scheduler), instead of looping in the background.
    public var glookoTriggerSecret: String?
    /// Where `set-librelinkup` keeps LibreLinkUp logins. With it the server polls the CGM and raises Alerts itself.
    public var libreCredentialsFile: String?
    public var apns: APNsConfiguration?
    /// When set, the apps can ask Claude to review a Forecast; see `ClaudeReviews`.
    public var claude: ClaudeConfiguration?

    public init(databaseURL: String, host: String = "0.0.0.0", port: Int = 8080, glooko: GlookoBridgeConfiguration = .init(credentialsFile: nil), oauth: OAuthConfiguration? = nil) {
        self.databaseURL = databaseURL
        self.host = host
        self.port = port
        self.glooko = glooko
        self.oauth = oauth
    }

    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        guard let databaseURL = environment["DATABASE_URL"], !databaseURL.isEmpty else {
            throw ConfigurationError.missing("DATABASE_URL")
        }
        var configuration = ServerConfiguration(databaseURL: databaseURL)
        if let host = environment["HOST"], !host.isEmpty { configuration.host = host }
        if let rawPort = environment["PORT"], !rawPort.isEmpty {
            guard let port = Int(rawPort) else { throw ConfigurationError.invalid("PORT must be a number") }
            configuration.port = port
        }
        if let file = environment["GLOOKO_CREDENTIALS_FILE"], !file.isEmpty { configuration.glooko.credentialsFile = file }
        if let secret = environment["GLOOKO_TRIGGER_SECRET"], !secret.isEmpty { configuration.glookoTriggerSecret = secret }
        if let file = environment["LIBRE_CREDENTIALS_FILE"], !file.isEmpty { configuration.libreCredentialsFile = file }
        configuration.apns = try apnsConfiguration(environment)
        if let key = environment["ANTHROPIC_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            var claude = ClaudeConfiguration(apiKey: key)
            if let rawURL = environment["ANTHROPIC_BASE_URL"], !rawURL.isEmpty {
                guard let url = URL(string: rawURL) else { throw ConfigurationError.invalid("ANTHROPIC_BASE_URL is not a URL") }
                claude.baseURL = url
            }
            configuration.claude = claude
        }
        if let rawURL = environment["GLOOKO_SIGN_IN_URL"], !rawURL.isEmpty {
            guard let url = URL(string: rawURL) else { throw ConfigurationError.invalid("GLOOKO_SIGN_IN_URL is not a URL") }
            configuration.glooko.signInURL = url
        }
        if let publicURL = environment["PUBLIC_URL"], !publicURL.isEmpty {
            var oauth = try OAuthConfiguration(publicURL: publicURL)
            oauth.allowAccountTokens = environment["MCP_ACCOUNT_TOKENS"] == "allow"
            configuration.oauth = oauth
        }
        let onCloudRun = !(environment["K_SERVICE"] ?? "").isEmpty
        if onCloudRun, configuration.oauth == nil {
            throw ConfigurationError.invalid("PUBLIC_URL must be set on Cloud Run: without it /mcp would take the never-expiring account tokens from the whole internet")
        }
        if let rawHops = environment["TRUSTED_PROXY_HOPS"], !rawHops.isEmpty {
            guard let hops = Int(rawHops), (0...8).contains(hops) else { throw ConfigurationError.invalid("TRUSTED_PROXY_HOPS must be a number from 0 to 8") }
            configuration.trustedProxyHops = hops
        } else if onCloudRun {
            configuration.trustedProxyHops = 1
        }
        return configuration
    }
}

private func apnsConfiguration(_ environment: [String: String]) throws -> APNsConfiguration? {
    guard let keyFile = environment["APNS_KEY_FILE"], !keyFile.isEmpty else { return nil }
    guard let keyId = environment["APNS_KEY_ID"], !keyId.isEmpty, let teamId = environment["APNS_TEAM_ID"], !teamId.isEmpty else {
        throw ConfigurationError.missing("APNS_KEY_ID and APNS_TEAM_ID")
    }
    guard let pem = try? String(contentsOfFile: keyFile, encoding: .utf8) else {
        throw ConfigurationError.invalid("cannot read APNS_KEY_FILE")
    }
    var apns = APNsConfiguration(keyId: keyId, teamId: teamId, topic: environment["APNS_TOPIC"].flatMap { $0.isEmpty ? nil : $0 } ?? "com.sugarbar.Sugarbar", privateKeyPEM: pem)
    apns.criticalAlerts = environment["APNS_CRITICAL_ALERTS"] == "1"
    apns.host = environment["APNS_HOST"].flatMap { $0.isEmpty ? nil : $0 }
    return apns
}

struct HealthResponse: ResponseEncodable { let status: String }

public func buildApplication(_ configuration: ServerConfiguration, logger: Logger) throws -> some ApplicationProtocol {
    try buildApplication(configuration, logger: logger, claudeTransport: nil)
}

/// `claudeTransport` stands in for Anthropic in tests.
func buildApplication(_ configuration: ServerConfiguration, logger: Logger, claudeTransport: (any HTTPTransport)?) throws -> some ApplicationProtocol {
    let db = PostgresClient(
        configuration: try postgresConfiguration(url: configuration.databaseURL),
        backgroundLogger: logger
    )

    let router = Router(context: AppContext.self)
    router.add(middleware: RequestLogMiddleware(logger: logger))
    router.add(middleware: ErrorMiddleware())
    router.get("/v1/health") { _, _ in HealthResponse(status: "ok") }

    let authenticated = router.group("v1").add(middleware: AuthMiddleware(db: db))
    authenticated.post("sync") { request, context in try await Sync.handle(request: request, context: context, db: db) }
    authenticated.post("readings") { request, context in try await Readings.upload(request: request, context: context, db: db) }
    authenticated.get("readings") { request, context in try await Readings.list(request: request, context: context, db: db) }
    authenticated.post("doses") { request, context in try await Doses.upload(request: request, context: context, db: db) }
    authenticated.get("doses") { request, context in try await Doses.list(request: request, context: context, db: db) }

    let pushHTTP = makeGlookoHTTPClient()
    let apns = try configuration.apns.map { try APNsClient(configuration: $0, http: pushHTTP) }
    let sender: PushSender? = apns
    authenticated.post("push/devices") { request, context in try await PushDevices.register(request: request, context: context, db: db) }
    authenticated.delete("push/devices/:token") { request, context in try await PushDevices.remove(request: request, context: context, db: db) }
    authenticated.get("push/status") { _, context in try await PushDevices.status(context: context, db: db) }
    authenticated.post("push/test") { request, context in try await PushDevices.test(request: request, context: context, db: db, sender: sender) }
    let pushesGlucose = apns != nil && configuration.libreCredentialsFile != nil
    authenticated.post("push/live-activity") { request, context in
        try await LiveActivities.register(request: request, context: context, db: db, pushes: pushesGlucose)
    }
    authenticated.delete("push/live-activity/:device") { request, context in
        try await LiveActivities.remove(request: request, context: context, db: db)
    }

    let limits = RateLimits(db: db)
    let reviews = ClaudeReviews(
        configuration: configuration.claude,
        transport: claudeTransport ?? AsyncHTTPTransport(http: pushHTTP, timeout: .seconds(Int64(claudeReviewTimeout))),
        limits: limits
    )
    authenticated.get("forecast/review") { _, _ in reviews.availability() }
    authenticated.post("forecast/review") { request, context in try await reviews.review(request: request, context: context) }

    let oauth = configuration.oauth.map { OAuthStore(db: db, configuration: $0) }
    if let oauth {
        let clients = ClientAddress(trustedProxyHops: configuration.trustedProxyHops)
        OAuthRoutes(store: oauth, limits: limits, clients: clients).register(on: router.group().add(middleware: StrictTransportMiddleware()))
    }

    let mcp = router.group("mcp")
    if oauth != nil { mcp.add(middleware: StrictTransportMiddleware()) }
    mcp.add(middleware: MCPGuardMiddleware(db: db, oauth: oauth, limits: limits))
    mcp.post { request, context in try await MCPTransport.post(request: request, context: context, db: db) }
    mcp.get { _, _ in Response(status: .methodNotAllowed, headers: [.allow: "POST"]) }
    mcp.delete { _, _ in Response(status: .methodNotAllowed, headers: [.allow: "POST"]) }

    var services: [any Service] = [db, HTTPClientService(http: pushHTTP)]
    if let file = configuration.libreCredentialsFile {
        let alerts = ServerAlerts(
            db: db,
            logins: LibreCredentialsFile(path: file),
            source: LibreLinkUpSource(transport: AsyncHTTPTransport(http: pushHTTP)),
            sender: sender,
            criticalAlerts: configuration.apns?.criticalAlerts ?? false,
            liveActivities: apns.map { LiveActivities(db: db, sender: $0, logger: logger) },
            logger: logger
        )
        if let secret = configuration.glookoTriggerSecret {
            router.post("internal/alerts/run") { request, _ in
                guard TriggerSecret.matches(request.headers[.authorization], secret: secret) else { throw APIError.unauthorized }
                try await alerts.tick()
                return HealthResponse(status: "ok")
            }
        } else {
            services.append(alerts)
        }
    }
    if configuration.glooko.credentialsFile != nil {
        if let secret = configuration.glookoTriggerSecret {
            var glooko = configuration.glooko
            glooko.readInterval = 0
            let http = makeGlookoHTTPClient()
            let bridge = GlookoBridge(db: db, configuration: glooko, http: http, logger: logger)
            router.post("internal/glooko/run") { request, _ in
                guard TriggerSecret.matches(request.headers[.authorization], secret: secret) else { throw APIError.unauthorized }
                try await bridge.tick()
                return HealthResponse(status: "ok")
            }
            services.append(HTTPClientService(http: http))
        } else {
            services.append(GlookoBridge(db: db, configuration: configuration.glooko, http: makeGlookoHTTPClient(), logger: logger))
        }
    }

    var app = Application(
        router: router,
        configuration: .init(address: .hostname(configuration.host, port: configuration.port), serverName: "sugarbar-server"),
        services: services,
        logger: logger
    )
    app.beforeServerStarts {
        try await Migrations.run(on: db, logger: logger)
    }
    return app
}

func makeGlookoHTTPClient() -> HTTPClient {
    var configuration = HTTPClient.Configuration()
    configuration.redirectConfiguration = .disallow
    return HTTPClient(eventLoopGroup: HTTPClient.defaultEventLoopGroup, configuration: configuration)
}

struct HTTPClientService: Service {
    let http: HTTPClient

    func run() async throws {
        try? await gracefulShutdown()
        try await http.shutdown()
    }
}

enum TriggerSecret {
    static func matches(_ header: String?, secret: String) -> Bool {
        guard let header, header.lowercased().hasPrefix("bearer ") else { return false }
        return Tokens.hash(String(header.dropFirst("bearer ".count))) == Tokens.hash(secret)
    }
}
