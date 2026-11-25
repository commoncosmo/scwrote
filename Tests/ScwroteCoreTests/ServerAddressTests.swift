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

struct KeyInTheClearTests {
    private func clear(_ typed: String) -> Bool { ServerAddress(typed)!.sendsKeyInTheClear }

    @Test func httpsNeverSendsTheKeyInTheClear() {
        #expect(!clear("https://example.com"))
        #expect(!clear("https://8.8.8.8"))
    }

    @Test func httpToAPublicHostDoes() {
        #expect(clear("http://example.com"))
        #expect(clear("example.com:11434"))
        #expect(clear("http://8.8.8.8:11434"))
        #expect(clear("http://172.32.0.1"))
        #expect(clear("http://192.169.0.1"))
        #expect(clear("http://[2001:db8::1]:11434"))
        #expect(clear("http://jethro.example.com"))
    }

    @Test func loopbackIsLocal() {
        #expect(!clear("http://localhost:11434"))
        #expect(!clear("http://LOCALHOST"))
        #expect(!clear("http://127.0.0.1:11434"))
        #expect(!clear("http://127.255.0.9"))
        #expect(!clear("http://[::1]:11434"))
    }

    @Test func privateIPv4IsLocal() {
        #expect(!clear("http://10.0.0.5"))
        #expect(!clear("http://172.16.0.1"))
        #expect(!clear("http://172.31.255.255"))
        #expect(!clear("http://192.168.1.20:11434"))
    }

    @Test func linkLocalIsLocal() {
        #expect(!clear("http://169.254.10.1"))
        #expect(!clear("http://[fe80::1]:11434"))
        #expect(!clear("http://[febf::1]"))
        #expect(clear("http://[fec0::1]"))
    }

    @Test func uniqueLocalIPv6IsLocal() {
        #expect(!clear("http://[fd12:3456::1]"))
    }

    @Test func bonjourNamesAreLocal() {
        #expect(!clear("http://jethro.local:11434"))
        #expect(!clear("http://Jethro.LOCAL."))
    }

    @Test func singleLabelNamesAreLocal() {
        #expect(!clear("jethro:11434"))
        #expect(!clear("http://jethro"))
    }

    @Test func numbersThatArentAddressesArentPrivate() {
        // Not a dotted quad: a name with dots, so not local.
        #expect(clear("http://10.0.0.5.example.com"))
    }
}
