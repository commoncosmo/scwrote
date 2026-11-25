import Foundation
import Security
import Testing

@testable import ScwroteCore

/// Whether this machine's login keychain can be written: a locked keychain, no
/// default keychain, or no GUI session (as on some CI runners) can't. Probed by
/// adding and deleting a throwaway item with the real `KeychainSecret`.
private let keychainUsable: Bool = {
    let probe = KeychainSecret(service: "scwrote-tests", account: UUID().uuidString)
    defer { try? probe.delete() }
    do {
        try probe.write("probe")
        return probe.read() == "probe"
    } catch let error as KeychainError {
        let unusable: [OSStatus] = [errSecInteractionNotAllowed, errSecNoDefaultKeychain, errSecNoSuchKeychain, errSecAuthFailed]
        return !unusable.contains(error.status)
    } catch { return true }
}()

@Suite struct KeychainSecretTests {
    @Test(.enabled(if: keychainUsable, "needs a usable login keychain"))
    func writesReadsReplacesAndDeletes() throws {
        let secret = KeychainSecret(service: "scwrote-tests", account: UUID().uuidString)
        defer { try? secret.delete() }
        try secret.write("one")
        #expect(secret.read() == "one")
        try secret.write("two")
        #expect(secret.read() == "two")
        try secret.delete()
        #expect(secret.read() == nil)
        try secret.delete()
    }

    @Test(.enabled(if: keychainUsable, "needs a usable login keychain"))
    func readingAMissingItemIsNil() {
        #expect(KeychainSecret(service: "scwrote-tests", account: UUID().uuidString).read() == nil)
    }
}
