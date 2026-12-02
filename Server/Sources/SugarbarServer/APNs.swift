import AsyncHTTPClient
import Crypto
import Foundation
import NIOCore
import NIOHTTP1
import Synchronization

public struct APNsConfiguration: Sendable {
    public var keyId: String
    public var teamId: String
    /// The app's bundle id.
    public var topic: String
    public var privateKeyPEM: String
    /// Urgent lows as Critical Alerts; only once Apple has granted the app the entitlement.
    public var criticalAlerts = false
    /// Sends every push here instead of choosing by each token's environment; a sandbox-only key needs `api.sandbox.push.apple.com`.
    public var host: String?

    public init(keyId: String, teamId: String, topic: String, privateKeyPEM: String) {
        self.keyId = keyId
        self.teamId = teamId
        self.topic = topic
        self.privateKeyPEM = privateKeyPEM
    }
}

struct PushMessage: Equatable, Sendable {
    enum Level: String, Sendable {
        case active
        case timeSensitive = "time-sensitive"
        case critical
    }

    var title: String
    var body: String
    /// Collapse id and thread: a repeat of the same family replaces the earlier banner.
    var family: String
    var level: Level
}

enum PushResult: Equatable, Sendable {
    case delivered
    /// Apple says the token is no longer valid for this app; it is deleted.
    case invalidToken(String)
    case failed(String)
}

protocol PushSender: Sendable {
    func send(_ message: PushMessage, to device: PushDevice) async -> PushResult
}

/// Token-based (.p8) APNs over HTTP/2.
final class APNsClient: PushSender {
    static let tokenLifetime: TimeInterval = 50 * 60
    static let expiry: TimeInterval = 30 * 60

    private let configuration: APNsConfiguration
    private let key: P256.Signing.PrivateKey
    private let http: HTTPClient
    private let now: @Sendable () -> Date
    private let cachedToken = Mutex<(jwt: String, issuedAt: Date)?>(nil)

    init(configuration: APNsConfiguration, http: HTTPClient, now: @escaping @Sendable () -> Date = Date.init) throws {
        self.configuration = configuration
        do {
            key = try P256.Signing.PrivateKey(pemRepresentation: configuration.privateKeyPEM)
        } catch {
            throw ConfigurationError.invalid("the APNs key is not a PEM P-256 private key (.p8)")
        }
        self.http = http
        self.now = now
    }

    func send(_ message: PushMessage, to device: PushDevice) async -> PushResult {
        let host = configuration.host ?? (device.environment == .production ? "api.push.apple.com" : "api.sandbox.push.apple.com")
        var request = HTTPClientRequest(url: "https://\(host)/3/device/\(device.token)")
        request.method = .POST
        do {
            request.headers.add(name: "authorization", value: "bearer \(try providerToken())")
        } catch {
            return .failed("cannot sign the APNs token")
        }
        request.headers.add(name: "apns-topic", value: configuration.topic)
        request.headers.add(name: "apns-push-type", value: "alert")
        request.headers.add(name: "apns-priority", value: "10")
        request.headers.add(name: "apns-expiration", value: String(Int(now().addingTimeInterval(Self.expiry).timeIntervalSince1970)))
        request.headers.add(name: "apns-collapse-id", value: message.family)
        request.body = .bytes(ByteBuffer(data: Self.payload(message, criticalAlerts: configuration.criticalAlerts)))
        do {
            let response = try await http.execute(request, timeout: .seconds(15))
            let body = try await response.body.collect(upTo: 64 << 10)
            let reason = (try? JSONDecoder().decode([String: String].self, from: Data(buffer: body)))?["reason"] ?? "HTTP \(response.status.code)"
            switch response.status.code {
            case 200:
                return .delivered
            case 410:
                return .invalidToken(reason)
            case 400 where ["BadDeviceToken", "DeviceTokenNotForTopic"].contains(reason):
                return .invalidToken(reason)
            case 403 where reason == "ExpiredProviderToken" || reason == "InvalidProviderToken":
                cachedToken.withLock { $0 = nil }
                return .failed(reason)
            default:
                return .failed(reason)
            }
        } catch {
            return .failed("\(type(of: error))")
        }
    }

    static func payload(_ message: PushMessage, criticalAlerts: Bool) -> Data {
        let level = message.level == .critical && !criticalAlerts ? .timeSensitive : message.level
        var aps: [String: Any] = [
            "alert": ["title": message.title, "body": message.body],
            "thread-id": message.family,
            "interruption-level": level.rawValue,
            // Lets iOS wake the app to refresh its widget; the banner shows either way.
            "content-available": 1,
        ]
        aps["sound"] = level == .critical ? ["critical": 1, "name": "default", "volume": 1.0] as [String: Any] : "default"
        return try! JSONSerialization.data(withJSONObject: ["aps": aps, "family": message.family], options: [.sortedKeys])
    }

    /// Apple refuses a provider token older than an hour and throttles ones renewed more often than every 20 minutes.
    func providerToken() throws -> String {
        let date = now()
        if let cached = cachedToken.withLock({ $0 }), date.timeIntervalSince(cached.issuedAt) < Self.tokenLifetime {
            return cached.jwt
        }
        let header = Self.base64URL(try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": configuration.keyId], options: [.sortedKeys]))
        let claims = Self.base64URL(try JSONSerialization.data(withJSONObject: ["iss": configuration.teamId, "iat": Int(date.timeIntervalSince1970)], options: [.sortedKeys]))
        let signature = try key.signature(for: Data("\(header).\(claims)".utf8))
        let jwt = "\(header).\(claims).\(Self.base64URL(signature.rawRepresentation))"
        cachedToken.withLock { $0 = (jwt, date) }
        return jwt
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
