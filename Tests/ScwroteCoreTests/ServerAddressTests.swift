import Testing
@testable import ScwroteCore

struct ServerAddressTests {
    @Test func normalizesAddresses() {
        #expect(ServerAddress("jethro:11434")?.baseURL.absoluteString == "http://jethro:11434/v1")
        #expect(ServerAddress("  http://jethro:11434/ ")?.baseURL.absoluteString == "http://jethro:11434/v1")
        #expect(ServerAddress("https://h/v1")?.baseURL.absoluteString == "https://h/v1")
        #expect(ServerAddress("https://h/v1/")?.baseURL.absoluteString == "https://h/v1")
        #expect(ServerAddress("h/api")?.baseURL.absoluteString == "http://h/api/v1")
        #expect(ServerAddress("ftp://h") == nil)
        #expect(ServerAddress("") == nil)
        #expect(ServerAddress("   ") == nil)
    }

    @Test func namesTheHostAndKey() {
        let address = ServerAddress("jethro:11434")!
        #expect(address.host == "jethro")
        #expect(address.hostAndPort == "jethro:11434")
        #expect(address.keychainAccount == "http://jethro:11434/v1")
        #expect(ServerAddress("https://example.com")!.hostAndPort == "example.com")
    }
}
