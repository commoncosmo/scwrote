import Testing
@testable import ScwroteCore

struct ProofreadKeysTests {
    @Test func readsTheKeys() {
        var reader = ProofreadKeyReader()
        #expect(reader.read(.character("j")) == .down)
        #expect(reader.read(.down) == .down)
        #expect(reader.read(.character("k")) == .up)
        #expect(reader.read(.up) == .up)
        #expect(reader.read(.enter) == .accept)
        #expect(reader.read(.character("x")) == .skip)
        #expect(reader.read(.character("A")) == .acceptAll)
        #expect(reader.read(.escape) == .leave)
        #expect(reader.read(.character("a")) == nil)
        #expect(reader.read(.character("X")) == nil)
        #expect(reader.read(.left) == nil)
        #expect(reader.read(.halfPageDown) == nil)
    }
}
