import Foundation
import Testing
@testable import ScwroteCore

struct OpenAIChatTests {
    private func object(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private let schema = ModelResponseFormat(
        name: "edits", schemaJSON: #"{"type":"object","properties":{"edits":{"type":"array"}}}"#)

    private func request(thinking: Bool = true, tools: [ModelTool] = []) -> ModelRequest {
        ModelRequest(
            messages: [
                ModelMessage(role: .system, content: "Be brief.", toolCallID: nil),
                ModelMessage(role: .user, content: "Fix this.", toolCallID: nil),
            ],
            responseFormat: schema, tools: tools, temperature: nil, allowsThinking: thinking)
    }

    private func decode(_ chunk: String) throws -> [ModelEvent] {
        var assembler = ToolCallAssembler()
        return try OpenAIChat.decodeChunk(chunk, into: &assembler)
    }

    @Test func bodyStreamsWithSchemaAndNoThinkingFlagByDefault() throws {
        let body = try object(OpenAIChat.requestBody(model: "m", request: request()))
        #expect(body["stream"] as? Bool == true)
        #expect(body["model"] as? String == "m")
        let messages = try #require(body["messages"] as? [[String: Any]])
        #expect(messages.map { $0["role"] as? String } == ["system", "user"])
        #expect(messages.map { $0["content"] as? String } == ["Be brief.", "Fix this."])
        let format = try #require(body["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        let inner = try #require(format["json_schema"] as? [String: Any])
        #expect(inner["name"] as? String == "edits")
        #expect(inner["strict"] as? Bool == true)
        let schema = try #require(inner["schema"] as? [String: Any])
        #expect(schema["type"] as? String == "object")
        #expect(body["reasoning_effort"] == nil)
        #expect(body["max_tokens"] == nil)
    }

    @Test func bodyCarriesTheReplyCap() throws {
        var capped = request()
        capped.maxTokens = 4024
        let body = try object(OpenAIChat.requestBody(model: "m", request: capped))
        #expect(body["max_tokens"] as? Int == 4024)
    }

    @Test func bodyAddsReasoningEffortNoneWhenThinkingIsOff() throws {
        let body = try object(OpenAIChat.requestBody(model: "m", request: request(thinking: false)))
        #expect(body["reasoning_effort"] as? String == "none")
    }

    @Test func bodyCarriesTools() throws {
        let tool = ModelTool(
            name: "search", description: "Looks up.",
            parametersJSON: #"{"type":"object","properties":{"q":{"type":"string"}}}"#)
        let body = try object(OpenAIChat.requestBody(model: "m", request: request(tools: [tool])))
        let tools = try #require(body["tools"] as? [[String: Any]])
        #expect(tools.count == 1)
        #expect(tools[0]["type"] as? String == "function")
        let function = try #require(tools[0]["function"] as? [String: Any])
        #expect(function["name"] as? String == "search")
        #expect(function["description"] as? String == "Looks up.")
        let parameters = try #require(function["parameters"] as? [String: Any])
        #expect(parameters["type"] as? String == "object")
    }

    @Test func decodesContentAndBothReasoningFields() throws {
        func chunk(_ delta: String) -> String {
            #"{"choices":[{"index":0,"delta":\#(delta),"finish_reason":null}]}"#
        }
        #expect(try decode(chunk(#"{"content":"Hi"}"#)) == [.text("Hi")])
        #expect(try decode(chunk(#"{"content":"","reasoning":"Ok"}"#)) == [.thinking("Ok")])
        #expect(try decode(chunk(#"{"reasoning_content":"Hm"}"#)) == [.thinking("Hm")])
        #expect(try decode(chunk(#"{"content":"","reasoning":""}"#)) == [])
        #expect(try decode(chunk(#"{"role":"assistant","content":""}"#)) == [])
    }

    @Test func decodesFinishReasons() throws {
        func finish(_ reason: String) throws -> [ModelEvent] {
            try decode(#"{"choices":[{"index":0,"delta":{},"finish_reason":"\#(reason)"}]}"#)
        }
        #expect(try finish("stop") == [.done(.stop)])
        #expect(try finish("length") == [.done(.length)])
        #expect(try finish("tool_calls") == [.done(.toolCalls)])
        #expect(try finish("content_filter") == [.done(.other("content_filter"))])
    }

    @Test func doneMarkerYieldsNothing() throws {
        #expect(OpenAIChat.isDone("[DONE]"))
        #expect(!OpenAIChat.isDone("{}"))
        #expect(try decode("[DONE]") == [])
    }

    @Test func aStreamedErrorObjectThrows() {
        #expect(throws: ModelError.serverError(message: "model crashed")) {
            try decode(#"{"error":{"message":"model crashed","type":"server_error"}}"#)
        }
        #expect(throws: ModelError.serverError(message: "out of memory")) {
            try decode(#"{"error":"out of memory"}"#)
        }
    }

    @Test func malformedChunkThrows() {
        #expect(throws: ModelError.malformedReply) { try decode("not json") }
    }

    @Test func assemblesToolCallsAcrossChunks() throws {
        var assembler = ToolCallAssembler()
        let first = #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"search","arguments":"{\"q\":"}}]},"finish_reason":null}]}"#
        let second = #"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"x\"}"}}]},"finish_reason":null}]}"#
        let last = #"{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"#
        #expect(try OpenAIChat.decodeChunk(first, into: &assembler) == [])
        #expect(try OpenAIChat.decodeChunk(second, into: &assembler) == [])
        #expect(try OpenAIChat.decodeChunk(last, into: &assembler) == [
            .toolCall(id: "c1", name: "search", arguments: #"{"q":"x"}"#),
            .done(.toolCalls),
        ])
    }

    @Test func decodesTheRecordedOllamaStream() throws {
        var parser = ServerSentEventParser()
        var assembler = ToolCallAssembler()
        var events: [ModelEvent] = []
        var sawDone = false
        for payload in parser.feed(Array(Self.recordedStream.utf8)) {
            if OpenAIChat.isDone(payload) { sawDone = true; continue }
            events += try OpenAIChat.decodeChunk(payload, into: &assembler)
        }
        #expect(sawDone)
        let firstText = try #require(events.firstIndex { if case .text = $0 { true } else { false } })
        let thinking = events[..<firstText].compactMap { event -> String? in
            if case .thinking(let s) = event { s } else { nil }
        }
        #expect(thinking.joined() == "Okay, let's see")
        #expect(events[..<firstText].count == 5)
        let text = events.compactMap { event -> String? in
            if case .text(let s) = event { s } else { nil }
        }.joined()
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let edits = try #require(parsed["edits"] as? [[String: String]])
        #expect(edits == [["original": "was", "reason": "Plural; use were", "replacement": "were"]])
        #expect(events.last == .done(.stop))
    }

    /// A trimmed copy of a real stream from Ollama (granite4.2:8b) through its
    /// OpenAI-compatible endpoint: reasoning, then the JSON, then the finish.
    static let recordedStream = #"""
data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"role":"assistant","content":"","reasoning":"Okay"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"","reasoning":","},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"","reasoning":" let"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"","reasoning":"'s"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"","reasoning":" see"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"{"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"\n"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":" \""},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"edits"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"\":"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":" [{\""},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"original"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"\":\""},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"was"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"\",\""},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"reason"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"\":\""},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"Plural"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":";"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":" use "},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"were"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"\",\""},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"replacement"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"\":\""},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"were"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"\"}"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"]"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"\n"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{"content":"}"},"finish_reason":null}]}

data: {"id":"chatcmpl-665","object":"chat.completion.chunk","created":1795563263,"model":"granite4.2:8b-q8_0","system_fingerprint":"fp_ollama","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: [DONE]


"""#
}
