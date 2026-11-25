import Testing
@testable import ScwroteCore

struct ServerSentEventsTests {
    @Test func splitsEventsAcrossFeeds() {
        var parser = ServerSentEventParser()
        #expect(parser.feed(Array("data: {\"a\"".utf8)) == [])
        #expect(parser.feed(Array(":1}\n\n".utf8)) == ["{\"a\":1}"])
    }

    @Test func joinsMultiLineData() {
        var parser = ServerSentEventParser()
        #expect(parser.feed(Array("data: a\ndata: b\n\n".utf8)) == ["a\nb"])
    }

    @Test func ignoresCommentsAndCRLF() {
        var parser = ServerSentEventParser()
        #expect(parser.feed(Array(": keepalive\r\ndata: x\r\n\r\n".utf8)) == ["x"])
    }

    @Test func skipsEventsWithEmptyData() {
        var parser = ServerSentEventParser()
        #expect(parser.feed(Array("data:\n\ndata\n\ndata: \n\ndata: y\n\n".utf8)) == ["y"])
    }

    @Test func keepsAMultibyteCharacterSplitAcrossFeeds() {
        var parser = ServerSentEventParser()
        let bytes = Array("data: caf\u{E9} \u{1F600}\n\n".utf8)
        let cut = bytes.firstIndex(of: 0xC3)! + 1
        #expect(parser.feed(bytes[..<cut]) == [])
        #expect(parser.feed(bytes[cut...]) == ["caf\u{E9} \u{1F600}"])
        let emoji = bytes.firstIndex(of: 0xF0)! + 2
        var again = ServerSentEventParser()
        #expect(again.feed(bytes[..<emoji]) == [])
        #expect(again.feed(bytes[emoji...]) == ["caf\u{E9} \u{1F600}"])
    }

    @Test func toleratesCRLFSplitAcrossFeeds() {
        var parser = ServerSentEventParser()
        #expect(parser.feed(Array("data: x\r".utf8)) == [])
        #expect(parser.feed(Array("\n\r".utf8)) == [])
        #expect(parser.feed(Array("\n".utf8)) == ["x"])
    }
}
