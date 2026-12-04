#if canImport(FoundationModels)
import Foundation
import FoundationModels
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

    private func mapped(_ error: Error) -> ModelError? { OnDeviceBackend.map(error) as? ModelError }

    @Test func mapsMacOS26GenerationErrors() {
        typealias GenerationError = LanguageModelSession.GenerationError
        let context = GenerationError.Context(debugDescription: "test")
        #expect(mapped(GenerationError.exceededContextWindowSize(context)) == .cutOff)
        #expect(mapped(GenerationError.decodingFailure(context)) == .malformedReply)
        #expect(mapped(GenerationError.assetsUnavailable(context))
            == .onDeviceUnavailable(reason: "Apple's model is still downloading"))
        let guardrail = OnDeviceBackend.map(GenerationError.guardrailViolation(context))
        #expect(guardrail is GenerationError)
        #expect(OnDeviceBackend.map(GenerationError.rateLimited(context)) is GenerationError)
    }

    // These types exist only in the macOS 27 SDK, which ships with Swift 6.4.
    #if compiler(>=6.4)
    @Test func mapsMacOS27Errors() throws {
        guard #available(macOS 27, *) else { return }
        let overflow = LanguageModelError.contextSizeExceeded(
            .init(contextSize: 4096, tokenCount: 5000, debugDescription: "test"))
        #expect(mapped(overflow) == .cutOff)
        #expect(mapped(GeneratedContent.ParsingError(rawContent: "{", debugDescription: "test")) == .malformedReply)
        #expect(mapped(SystemLanguageModel.Error.assetsUnavailable(.init(debugDescription: "test")))
            == .onDeviceUnavailable(reason: "Apple's model is still downloading"))
        #expect(OnDeviceBackend.map(LanguageModelSession.Error.concurrentRequests) is LanguageModelSession.Error)
    }
    #endif

    @Test func leavesOtherErrorsAlone() {
        #expect(mapped(ModelError.timedOut) == .timedOut)
        #expect(OnDeviceBackend.map(CancellationError()) is CancellationError)
    }

    @Test(.enabled(if: OnDeviceBackend.availability() == .available))
    func aFullContextWindowIsACutOffReply() async {
        let request = ModelRequest(messages: [
            ModelMessage(role: .user, content: String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 2000)),
        ])
        await #expect(throws: ModelError.cutOff) { try await collect(request) }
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
