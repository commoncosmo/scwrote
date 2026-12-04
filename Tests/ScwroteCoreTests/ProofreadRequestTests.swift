import Foundation
import Testing
@testable import ScwroteCore

struct ProofreadRequestTests {
    @Test func requestCarriesSchemaPartAndThinkingFlag() throws {
        let part = ProofreadPart(text: "Teh cat sat.\n\nIt was `ls` time.", startOffset: 40, protectedOffsets: [24..<28])
        let request = ProofreadRequest.make(for: part, allowsThinking: false)
        #expect(request.messages.count == 2)
        #expect(request.messages[0].role == .system)
        #expect(request.messages[0].content.contains("original"))
        #expect(request.messages[0].content.contains("URLs"))
        #expect(request.messages[1] == ModelMessage(role: .user, content: part.text))
        #expect(request.responseFormat?.schemaJSON == ProofreadRequest.schemaJSON)
        #expect(request.tools.isEmpty)
        #expect(request.allowsThinking == false)
        #expect(ProofreadRequest.make(for: part, allowsThinking: true).allowsThinking == true)

        // The schema is valid JSON: an object whose `edits` items need all three strings.
        let schema = try #require(
            try JSONSerialization.jsonObject(with: Data(ProofreadRequest.schemaJSON.utf8)) as? [String: Any])
        #expect(schema["required"] as? [String] == ["edits"])
        let edits = try #require((schema["properties"] as? [String: Any])?["edits"] as? [String: Any])
        let item = try #require(edits["items"] as? [String: Any])
        #expect(Set(item["required"] as? [String] ?? []) == ["original", "replacement", "reason"])
        let properties = try #require(item["properties"] as? [String: [String: String]])
        #expect(properties.values.allSatisfy { $0["type"] == "string" })
    }

    /// A reply may restate the whole part a few times over, plus room to
    /// think; past that the model is repeating itself.
    @Test func requestCapsTheReplyByThePartsLength() {
        let part = ProofreadPart(text: String(repeating: "a", count: 3000), startOffset: 0, protectedOffsets: [])
        #expect(ProofreadRequest.make(for: part, allowsThinking: false).maxTokens == 4024)
        #expect(ProofreadRequest.make(for: part, allowsThinking: true).maxTokens == 8120)
        let short = ProofreadPart(text: "Teh cat.", startOffset: 0, protectedOffsets: [])
        #expect(ProofreadRequest.make(for: short, allowsThinking: false).maxTokens == 1032)
    }

    @Test func parsesEdits() throws {
        let reply = """
            {"edits": [
              {"original": "Teh cat", "replacement": "The cat", "reason": "Spelling"},
              {"original": "it were", "replacement": "it was", "reason": "Agreement", "confidence": 0.9}
            ]}
            """
        let expected = [
            ProposedEdit(original: "Teh cat", replacement: "The cat", reason: "Spelling"),
            ProposedEdit(original: "it were", replacement: "it was", reason: "Agreement"),
        ]
        #expect(try ProofreadRequest.parseEdits(reply, finish: .stop) == expected)
        #expect(try ProofreadRequest.parseEdits("```json\n\(reply)\n```\n", finish: .stop) == expected)
        #expect(try ProofreadRequest.parseEdits("  \n```\n\(reply)```", finish: .stop) == expected)
        #expect(try ProofreadRequest.parseEdits("{\"edits\": []}", finish: .stop) == [])
    }

    @Test func lengthFinishRanTooLong() {
        #expect(throws: ModelError.ranTooLong) {
            try ProofreadRequest.parseEdits("{\"edits\": []}", finish: .length)
        }
        #expect(throws: ModelError.ranTooLong) {
            try ProofreadRequest.parseEdits("{\"edits\": [{\"orig", finish: .length)
        }
    }

    @Test func garbageIsMalformed() {
        #expect(throws: ModelError.malformedReply) { try ProofreadRequest.parseEdits("{\"edits\": [", finish: .stop) }
        #expect(throws: ModelError.malformedReply) { try ProofreadRequest.parseEdits("", finish: .stop) }
        #expect(throws: ModelError.malformedReply) { try ProofreadRequest.parseEdits("Looks good!", finish: .stop) }
    }

    @Test func wrongShapeIsMalformed() {
        #expect(throws: ModelError.malformedReply) { try ProofreadRequest.parseEdits("{\"changes\": []}", finish: .stop) }
        #expect(throws: ModelError.malformedReply) { try ProofreadRequest.parseEdits("[]", finish: .stop) }
        #expect(throws: ModelError.malformedReply) { try ProofreadRequest.parseEdits("{\"edits\": {}}", finish: .stop) }
        #expect(throws: ModelError.malformedReply) {
            try ProofreadRequest.parseEdits("{\"edits\": [{\"original\": \"a\", \"replacement\": \"b\"}]}", finish: .stop)
        }
        #expect(throws: ModelError.malformedReply) {
            try ProofreadRequest.parseEdits(
                "{\"edits\": [{\"original\": \"a\", \"replacement\": 2, \"reason\": \"c\"}]}", finish: .stop)
        }
        #expect(throws: ModelError.malformedReply) { try ProofreadRequest.parseEdits("{\"edits\": [\"a\"]}", finish: .stop) }
    }
}
