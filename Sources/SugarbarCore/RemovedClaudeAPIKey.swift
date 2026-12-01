#if canImport(Security)
import Foundation

/// The app no longer calls the Claude API, so a key saved by an earlier version should not stay in the Keychain.
/// Runs at every launch: deleting a missing item is a no-op, and a locked Keychain gets another try next time.
public func removeStoredClaudeAPIKey(
    from store: CredentialStore = KeychainStore(servicePrefix: "no.ignite.sugarbar.anthropic")
) {
    do {
        try store.clearToken()
    } catch {
        logDiagnostic("removeClaudeAPIKey", error)
    }
}
#endif
