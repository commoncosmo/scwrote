#if canImport(FoundationModels)
import Foundation
import Testing
@testable import ScwroteCore

struct OnDeviceBackendTests {
    private static let proofreadingSchema = """
        {"type":"object","properties":{"edits":{"type":"array","items":{"type":"object","properties":\
        {"original":{"type":"string"},"replacement":{"type":"string"},"reason":{"type":"string"}},\
        "required":["original","replacement","reason"]}}},"required":["edits"]}
        """

    private func collect(_ request: ModelRequest) async throws -> [ModelEvent] {
        var events: [ModelEvent] = []
        for try await event in OnDeviceBackend().stream(request) { events.append(event) }
        return events
    }

    @Test func buildsTheProofreadingSchema() throws {
        _ = try OnDeviceBackend.generationSchema(fromJSON: Self.proofreadingSchema)
    }

    @Test func rejectsNumbers() {
        #expect(throws: ModelError.unsupportedSchema("number")) {
            try OnDeviceBackend.generationSchema(fromJSON: #"{"type":"number"}"#)
        }
    }

    @Test func rejectsNumbersNestedInAnObject() {
        #expect(throws: ModelError.unsupportedSchema("integer")) {
            try OnDeviceBackend.generationSchema(
                fromJSON: #"{"type":"object","properties":{"n":{"type":"integer"}}}"#)
        }
    }

    @Test func deltasCarryOnlyTheNewSuffix() {
        #expect(OnDeviceBackend.delta(from: "", to: "Hel") == "Hel")
        #expect(OnDeviceBackend.delta(from: "Hel", to: "Hello") == "lo")
        #expect(OnDeviceBackend.delta(from: "Hello", to: "Hello") == "")
        // A combining accent joins the previous character; only the accent is new.
        #expect(OnDeviceBackend.delta(from: "cafe", to: "cafe\u{301}") == "\u{301}")
    }

    @Test(.enabled(if: OnDeviceBackend.availability() == .available))
    func streamsAPlainReply() async throws {
        let events = try await collect(ModelRequest(messages: [
            ModelMessage(role: .system, content: "You follow instructions exactly."),
            ModelMessage(role: .user, content: "Reply with exactly: ok"),
        ]))
        let text = events.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined()
        #expect(!text.isEmpty)
        #expect(events.last == .done(.stop))
    }

    @Test(.enabled(if: OnDeviceBackend.availability() == .available))
    func returnsSchemaShapedJSON() async throws {
        let events = try await collect(ModelRequest(
            messages: [
                ModelMessage(role: .system, content: "You are a proofreader. List each spelling mistake as an edit."),
                ModelMessage(role: .user, content: "The cat sat on teh mat."),
            ],
            responseFormat: ModelResponseFormat(name: "proofreading", schemaJSON: Self.proofreadingSchema)))
        let texts = events.compactMap { if case .text(let t) = $0 { t } else { nil } }
        #expect(texts.count == 1)
        let object = try JSONSerialization.jsonObject(with: Data(try #require(texts.first).utf8)) as? [String: Any]
        #expect(object?["edits"] is [Any])
        #expect(events.last == .done(.stop))
    }

    @Test(.enabled(if: OnDeviceBackend.availability() == .available))
    func cancellingTheConsumerEndsTheStream() async throws {
        let request = ModelRequest(messages: [
            ModelMessage(role: .user, content: "Write a long story about a lighthouse keeper, at least 2000 words."),
        ])
        let started = Date()
        let consumer = Task {
            var count = 0
            for try await event in OnDeviceBackend().stream(request) {
                if case .text = event { count += 1 }
                if count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
            return count
        }
        let count = try await consumer.value
        #expect(count >= 1)
        #expect(Date().timeIntervalSince(started) < 10)
    }
}
#endif
