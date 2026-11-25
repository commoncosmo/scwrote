import Foundation
import Testing
@testable import ScwroteCore

@Suite(.serialized) struct ModelServerBackendTests {
    private let request = ModelRequest(messages: [ModelMessage(role: .user, content: "hi")])

    private func backend(
        key: String? = nil, headerTimeout: TimeInterval = 5, idleTimeout: TimeInterval = 5
    ) -> ModelServerBackend {
        ModelServerBackend(
            address: ServerAddress("jethro:11434")!, model: "m", key: key,
            session: StubURLProtocol.session(), headerTimeout: headerTimeout, idleTimeout: idleTimeout)
    }

    private func chunk(_ text: String, finish: String? = nil) -> String {
        let reason = finish.map { "\"\($0)\"" } ?? "null"
        return "data: {\"choices\":[{\"delta\":{\"content\":\"\(text)\"},\"finish_reason\":\(reason)}]}\n\n"
    }

    private func collect(_ backend: ModelServerBackend) async throws -> [ModelEvent] {
        var events: [ModelEvent] = []
        for try await event in backend.stream(request) { events.append(event) }
        return events
    }

    private func failure(_ backend: ModelServerBackend) async -> ModelError? {
        do {
            _ = try await collect(backend)
            return nil
        } catch {
            return error as? ModelError
        }
    }

    @Test func streamsEventsFromChunkedSSE() async throws {
        StubURLProtocol.reset(["/v1/chat/completions": .init(steps: [
            .data(Data(chunk("a").utf8)), .pause(0.02),
            .data(Data(chunk("b").utf8)), .pause(0.02),
            .data(Data((chunk("", finish: "stop") + "data: [DONE]\n\n").utf8)),
        ])])
        let events = try await collect(backend())
        #expect(events == [.text("a"), .text("b"), .done(.stop)])
    }

    @Test func sendsBearerKeyWhenStored() async throws {
        StubURLProtocol.reset(["/v1/chat/completions": .init(steps: [.data(Data("data: [DONE]\n\n".utf8))])])
        _ = try await collect(backend(key: "k"))
        #expect(StubURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer k")
        #expect(StubURLProtocol.requests.first?.httpMethod == "POST")
    }

    @Test func sendsNoAuthorizationWithoutKey() async throws {
        StubURLProtocol.reset(["/v1/chat/completions": .init(steps: [.data(Data("data: [DONE]\n\n".utf8))])])
        _ = try await collect(backend())
        #expect(StubURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func cancellingTheTaskStopsTheTransfer() async throws {
        StubURLProtocol.reset(["/v1/chat/completions": .init(steps: [
            .data(Data(chunk("a").utf8)), .pause(5), .data(Data(chunk("b").utf8)),
        ])])
        let backend = backend(idleTimeout: 10)
        let task = Task {
            for try await event in backend.stream(request) {
                #expect(event == .text("a"))
                break
            }
        }
        try await task.value
        for _ in 0..<100 where StubURLProtocol.stopCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(StubURLProtocol.stopCount >= 1)
    }

    @Test func idleGapEndsAsTimedOut() async {
        StubURLProtocol.reset(["/v1/chat/completions": .init(steps: [
            .data(Data(chunk("a").utf8)), .pause(1), .data(Data(chunk("b").utf8)),
        ])])
        #expect(await failure(backend(idleTimeout: 0.2)) == .timedOut)
    }

    /// A chat's reply may take as long to begin as the idle limit allows:
    /// Ollama sends no headers until it has loaded the model.
    @Test func noHeadersWithinTheIdleLimitEndsAsTimedOut() async {
        StubURLProtocol.reset(["/v1/chat/completions": .init(headerDelay: 1)])
        #expect(await failure(backend(headerTimeout: 0.1, idleTimeout: 0.2)) == .timedOut)
    }

    @Test func aChatWhoseHeadersComeAfterTheHeaderTimeoutStillStreams() async throws {
        StubURLProtocol.reset(["/v1/chat/completions": .init(headerDelay: 0.6, steps: [
            .data(Data((chunk("a", finish: "stop") + "data: [DONE]\n\n").utf8)),
        ])])
        let events = try await collect(backend(headerTimeout: 0.2, idleTimeout: 5))
        #expect(events == [.text("a"), .done(.stop)])
    }

    @Test func unreachableHostBecomesCantReach() async {
        StubURLProtocol.reset(["/v1/chat/completions": .init(failure: .cannotConnectToHost)])
        #expect(await failure(backend()) == .cantReach(hostAndPort: "jethro:11434"))
    }

    @Test func htmlErrorPageBecomesHTTPError() async {
        StubURLProtocol.reset(["/v1/chat/completions":
            .body("<html><body>Bad gateway</body></html>", status: 502, contentType: "text/html")])
        #expect(await failure(backend()) == .http(status: 502, message: nil))
    }

    @Test func jsonErrorBodyIsShown() async {
        StubURLProtocol.reset(["/v1/chat/completions":
            .body("{\"error\":{\"message\":\"bad schema\"}}", status: 400)])
        #expect(await failure(backend()) == .http(status: 400, message: "bad schema"))
    }

    @Test func stringErrorBodyIsShown() async {
        StubURLProtocol.reset(["/v1/chat/completions": .body("{\"error\":\"overloaded\"}", status: 503)])
        #expect(await failure(backend()) == .http(status: 503, message: "overloaded"))
    }

    @Test func notFoundModelBecomesModelNotFound() async {
        StubURLProtocol.reset(["/v1/chat/completions":
            .body("{\"error\":{\"message\":\"model \\\"x\\\" not found\"}}", status: 404)])
        #expect(await failure(backend()) == .modelNotFound(model: "x", host: "jethro"))
    }

    @Test func notFoundWithoutModelIsAnHTTPError() async {
        StubURLProtocol.reset(["/v1/chat/completions": .body("404 page not found", status: 404, contentType: "text/plain")])
        #expect(await failure(backend()) == .http(status: 404, message: nil))
    }

    @Test func rejectedKeyBecomesKeyRejected() async {
        StubURLProtocol.reset(["/v1/chat/completions": .body("{}", status: 401)])
        #expect(await failure(backend()) == .keyRejected)
    }

    @Test func streamedErrorSurfaces() async {
        StubURLProtocol.reset(["/v1/chat/completions": .init(steps: [
            .data(Data("data: {\"error\":{\"message\":\"out of memory\"}}\n\n".utf8)),
        ])])
        #expect(await failure(backend()) == .serverError(message: "out of memory"))
    }

    @Test func aJSONReplyThatIsNotAStreamIsAnError() async {
        StubURLProtocol.reset(["/v1/chat/completions": .body("{\"error\":{\"message\":\"nope\"}}")])
        #expect(await failure(backend()) == .serverError(message: "nope"))
        StubURLProtocol.reset(["/v1/chat/completions": .body("{\"choices\":[]}")])
        #expect(await failure(backend()) == .malformedReply)
    }

    @Test func aStreamWithNoEventsIsAnError() async {
        StubURLProtocol.reset(["/v1/chat/completions": .init(headers: [:], steps: [.data(Data(": hi\n\n".utf8))])])
        #expect(await failure(backend()) == .malformedReply)
    }

    /// The model list waits only the header timeout, however long the idle limit.
    @Test func modelListTimesOutWhenTheServerNeverAnswers() async {
        StubURLProtocol.reset(["/v1/models": .init(headerDelay: 1)])
        do {
            _ = try await backend(headerTimeout: 0.2, idleTimeout: 5).models()
            Issue.record("expected a timeout")
        } catch {
            #expect(error as? ModelError == .timedOut)
        }
    }

    @Test func listsModelsAndMarksOllamaCloudOnes() async throws {
        StubURLProtocol.reset([
            "/v1/models": .body("{\"data\":[{\"id\":\"b\"},{\"id\":\"a\"}]}"),
            "/api/tags": .body("{\"models\":[{\"name\":\"a\",\"remote_host\":\"\"},{\"name\":\"b\",\"remote_host\":\"https://ollama.com:443\"}]}"),
        ])
        let models = try await backend().models()
        #expect(models == [ModelInfo(id: "a", isCloud: false), ModelInfo(id: "b", isCloud: true)])
    }

    @Test func readsApiTagsUnderTheAddressesPathWithTheKey() async throws {
        StubURLProtocol.reset([
            "/ollama/v1/models": .body("{\"data\":[{\"id\":\"a\"}]}"),
            "/ollama/api/tags": .body("{\"models\":[{\"name\":\"a\",\"remote_host\":\"https://ollama.com:443\"}]}"),
        ])
        let backend = ModelServerBackend(
            address: ServerAddress("https://h/ollama/v1")!, model: "a", key: "k", session: StubURLProtocol.session())
        #expect(try await backend.models() == [ModelInfo(id: "a", isCloud: true)])
        let tags = StubURLProtocol.requests.first { $0.url?.path.hasSuffix("/api/tags") == true }
        #expect(tags?.url?.absoluteString == "https://h/ollama/api/tags")
        #expect(tags?.value(forHTTPHeaderField: "Authorization") == "Bearer k")
    }

    @Test func listsModelsWhenApiTagsFails() async throws {
        StubURLProtocol.reset([
            "/v1/models": .body("{\"data\":[{\"id\":\"a\"},{\"id\":\"b\"}]}"),
            "/api/tags": .body("nope", status: 404, contentType: "text/plain"),
        ])
        let models = try await backend().models()
        #expect(models == [ModelInfo(id: "a", isCloud: false), ModelInfo(id: "b", isCloud: false)])
    }
}
