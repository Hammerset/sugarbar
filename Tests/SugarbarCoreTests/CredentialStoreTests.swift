import Foundation
import Testing

@testable import SugarbarCore

@Suite struct CredentialsEnvironmentTests {
    @Test func readsCredentialsFromEnvironment() {
        let env = [
            "SUGARBAR_LIBRE_EMAIL": "a@b.no",
            "SUGARBAR_LIBRE_PASSWORD": "secret",
        ]
        #expect(Credentials.fromEnvironment(env) == Credentials(email: "a@b.no", password: "secret"))
    }

    @Test func returnsNilWhenEnvironmentIncomplete() {
        #expect(Credentials.fromEnvironment(["SUGARBAR_LIBRE_EMAIL": "a@b.no"]) == nil)
        #expect(Credentials.fromEnvironment([:]) == nil)
    }
}
