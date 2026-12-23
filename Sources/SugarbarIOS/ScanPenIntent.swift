import AppIntents
import Foundation
import Observation

/// Lets Siri, Shortcuts and the Action button ask the open app for a scan.
@MainActor
@Observable
final class PenScanRequest {
    static let shared = PenScanRequest()

    private(set) var requestedAt: Date?

    func request() { requestedAt = Date() }

    /// True once per request. One left over from before a sign-in must not open a scan later.
    func take() -> Bool {
        defer { requestedAt = nil }
        return requestedAt.map { Date().timeIntervalSince($0) < 60 } ?? false
    }
}

struct ScanPenIntent: AppIntent {
    static var title: LocalizedStringResource { "Scan Pen" }
    static var description: IntentDescription { "Opens Sugarbar ready to read a NovoPen over NFC." }
    static var openAppWhenRun: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult {
        PenScanRequest.shared.request()
        return .result()
    }
}

struct SugarbarShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ScanPenIntent(),
            phrases: ["Scan my pen with \(.applicationName)", "Scan pen in \(.applicationName)"],
            shortTitle: "Scan Pen",
            systemImageName: "wave.3.right.circle"
        )
    }
}
