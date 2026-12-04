import Testing
@testable import ScwroteCore

struct ModelInterfaceTests {
    @Test func errorMessagesUseTheExactCopy() {
        #expect(ModelError.cantReach(hostAndPort: "jethro:11434").message
            == "Couldn't reach jethro:11434. Check the address in Settings, AI.")
        #expect(ModelError.modelNotFound(model: "granite4.2:8b", host: "jethro").message
            == "The model granite4.2:8b isn't on jethro.")
        #expect(ModelError.cutOff.message == "The model's context is too small for this part.")
        #expect(ModelError.ranTooLong.message
            == "The model's reply ran too long and was stopped, probably because it kept repeating itself. "
            + "Try again, or choose another model in Settings, AI.")
        #expect(ModelError.malformedReply.message == "The model's reply wasn't in the expected form.")
        #expect(ModelError.http(status: 500, message: "boom").message == "The server answered 500: boom")
        #expect(ModelError.http(status: 502, message: nil).message
            == "The server answered 502. Check the address in Settings, AI.")
        #expect(ModelError.serverError(message: "out of memory").message
            == "The server reported an error: out of memory")
        #expect(ModelError.keyRejected.message == "The server rejected the key. Check it in Settings, AI.")
        #expect(ModelError.onDeviceUnavailable(reason: "not enabled").message
            == "On-device model unavailable: not enabled")
        #expect(ModelError.timedOut.message == "The model stopped responding.")
        #expect(ModelError.unsupportedSchema("dictionary").message
            == "Apple's model can't produce dictionary values.")
    }
}
