import CryptoKit
import Foundation
import SugarbarCore
import UIKit

/// This iPhone's APNs token and its registration with the Sync Server, which pushes Alerts while the app is closed.
@MainActor
enum PushRegistration {
    private enum Key {
        static let token = "push.deviceToken"
        static let registered = "push.registeredWith"
        static let registeredAt = "push.registeredAt"
    }

    /// Tokens can change after a restore or reinstall, and the server may drop one, so it is sent again daily.
    private static let refreshInterval: TimeInterval = 86400

    static var token: String? { UserDefaults.standard.string(forKey: Key.token) }

    /// The short hash the server lists in its status, matching `PushDevice.reference` on the server.
    static var reference: String? {
        token.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16) }.map(String.init)
    }

    static func received(_ deviceToken: Data) {
        UserDefaults.standard.set(deviceToken.map { String(format: "%02x", $0) }.joined(), forKey: Key.token)
        Task { await registerIfNeeded() }
    }

    static func registerIfNeeded(force: Bool = false) async {
        guard let token, let configuration = SyncSettingsStore().configuration() else { return }
        let target = "\(configuration.serverURL.absoluteString) \(token)"
        let defaults = UserDefaults.standard
        if !force, defaults.string(forKey: Key.registered) == target,
           let at = defaults.object(forKey: Key.registeredAt) as? Date, Date().timeIntervalSince(at) < refreshInterval {
            return
        }
        do {
            try await SyncClient(configuration: configuration, transport: URLSessionTransport())
                .registerPushDevice(token: token, environment: apsEnvironment, platform: "ios")
            defaults.set(target, forKey: Key.registered)
            defaults.set(Date(), forKey: Key.registeredAt)
        } catch {
            logDiagnostic("pushRegistration", error)
        }
    }

    /// The APNs environment the token belongs to. Builds installed from Xcode carry a development
    /// profile; App Store and TestFlight builds carry none and use production.
    static let apsEnvironment: String = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let key = text.range(of: "<key>aps-environment</key>"),
              let open = text.range(of: "<string>", range: key.upperBound..<text.endIndex),
              let close = text.range(of: "</string>", range: open.upperBound..<text.endIndex)
        else { return "production" }
        return String(text[open.upperBound..<close.lowerBound])
    }()
}
