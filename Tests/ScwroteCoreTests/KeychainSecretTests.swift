import Foundation
import Testing

@testable import ScwroteCore

@Suite struct KeychainSecretTests {
    @Test func writesReadsReplacesAndDeletes() throws {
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

    @Test func readingAMissingItemIsNil() {
        #expect(KeychainSecret(service: "scwrote-tests", account: UUID().uuidString).read() == nil)
    }
}
