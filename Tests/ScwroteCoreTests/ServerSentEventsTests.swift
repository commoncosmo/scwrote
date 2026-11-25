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
}
