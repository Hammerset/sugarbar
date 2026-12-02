#if canImport(Security)
import Foundation

/// The apps no longer call the Claude API or sign in to Glooko, so secrets saved by earlier versions should not stay in the Keychain.
/// Runs at every launch: deleting a missing item is a no-op, and a locked Keychain gets another try next time.
public func removeRetiredSecrets(
    claude: CredentialStore = KeychainStore(servicePrefix: "no.ignite.sugarbar.anthropic"),
    glooko: CredentialStore = KeychainStore(servicePrefix: "no.ignite.sugarbar.glooko")
) {
    do {
        try claude.clearToken()
    } catch {
        logDiagnostic("removeClaudeAPIKey", error)
    }
    do {
        try glooko.clearCredentials()
    } catch {
        logDiagnostic("removeGlookoLogin", error)
    }
}
#endif
