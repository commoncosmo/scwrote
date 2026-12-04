import Foundation

/// One change a model proposes, quoting the text it replaces.
public struct ProposedEdit: Equatable, Sendable {
    public let original: String
    public let replacement: String
    public let reason: String

    public init(original: String, replacement: String, reason: String) {
        self.original = original
        self.replacement = replacement
        self.reason = reason
    }
}

/// Builds the request that asks a model to proofread one part, and reads its reply.
public enum ProofreadRequest {
    /// The reply's shape: `{"edits": [{"original", "replacement", "reason"}]}`, all strings, all required.
    public static let schemaJSON = """
        {"type":"object","properties":{"edits":{"type":"array","items":{"type":"object",\
        "properties":{"original":{"type":"string"},"replacement":{"type":"string"},"reason":{"type":"string"}},\
        "required":["original","replacement","reason"],"additionalProperties":false}}},\
        "required":["edits"],"additionalProperties":false}
        """

    /// Kept short: small models follow short prompts better.
    static let systemPrompt = """
        You are a proofreader. Fix grammar, spelling, punctuation, flow, word choice and clarity in the user's text.
        Don't change its meaning or the writer's voice. Don't change markdown syntax, inline code or URLs.
        Reply with JSON: {"edits": [{"original": "...", "replacement": "...", "reason": "..."}]}
        - original: the text to change, copied exactly, with enough surrounding words that it appears only once in the text.
        - replacement: what original should become.
        - reason: why, in under ten words.
        If nothing needs fixing, reply {"edits": []}.
        """

    public static func make(for part: ProofreadPart, allowsThinking: Bool) -> ModelRequest {
        ModelRequest(
            messages: [
                ModelMessage(role: .system, content: systemPrompt),
                ModelMessage(role: .user, content: part.text),
            ],
            responseFormat: ModelResponseFormat(name: "proofreading_edits", schemaJSON: schemaJSON),
            allowsThinking: allowsThinking,
            maxTokens: maxTokens(for: part, allowsThinking: allowsThinking)
        )
    }

    /// The reply's token limit. Without one, a model that starts repeating
    /// itself runs until the server's context fills, minutes on a large one.
    /// A token is about four characters, so a token per character of the part
    /// lets the reply restate it about four times; thinking gets a fixed
    /// allowance on top. Replies seen in practice use under a third of this.
    static func maxTokens(for part: ProofreadPart, allowsThinking: Bool) -> Int {
        let reply = 1024 + part.text.count
        return allowsThinking ? reply + 4096 : reply
    }

    /// Reads the edits from a finished reply. A reply that hit the length limit
    /// throws `.ranTooLong`, even if what arrived parses; anything not in the
    /// expected shape throws `.malformedReply`. Extra keys are ignored, and a
    /// reply wrapped in a code fence is unwrapped.
    public static func parseEdits(_ reply: String, finish: ModelFinishReason) throws -> [ProposedEdit] {
        if finish == .length { throw ModelError.ranTooLong }
        guard let object = try? JSONSerialization.jsonObject(with: Data(unfenced(reply).utf8)),
              let root = object as? [String: Any],
              let edits = root["edits"] as? [Any]
        else { throw ModelError.malformedReply }
        return try edits.map { item in
            guard let edit = item as? [String: Any],
                  let original = edit["original"] as? String,
                  let replacement = edit["replacement"] as? String,
                  let reason = edit["reason"] as? String
            else { throw ModelError.malformedReply }
            return ProposedEdit(original: original, replacement: replacement, reason: reason)
        }
    }

    /// Strips surrounding whitespace and a Markdown code fence (```` ```json … ``` ````).
    private static func unfenced(_ reply: String) -> String {
        var text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("```") else { return text }
        if let newline = text.firstIndex(where: \.isNewline) {
            text = String(text[text.index(after: newline)...])
        } else {
            text = String(text.dropFirst(3))
        }
        if text.hasSuffix("```") { text = String(text.dropLast(3)) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
