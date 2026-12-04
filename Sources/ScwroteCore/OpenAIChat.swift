import Foundation

/// Builds the pieces of an OpenAI-style streaming chat completion: the request
/// body and the decoding of each streamed chunk.
public enum OpenAIChat {
    public static func requestBody(model: String, request: ModelRequest) -> Data {
        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "messages": request.messages.map { message -> [String: Any] in
                var object: [String: Any] = ["role": message.role.rawValue, "content": message.content]
                if let id = message.toolCallID { object["tool_call_id"] = id }
                return object
            },
        ]
        if let format = request.responseFormat {
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": [
                    "name": format.name,
                    "strict": true,
                    "schema": jsonObject(format.schemaJSON),
                ] as [String: Any],
            ] as [String: Any]
        }
        if !request.tools.isEmpty {
            body["tools"] = request.tools.map { tool -> [String: Any] in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": jsonObject(tool.parametersJSON),
                    ] as [String: Any],
                ]
            }
        }
        if let temperature = request.temperature { body["temperature"] = temperature }
        if !request.allowsThinking { body["reasoning_effort"] = "none" }
        if let maxTokens = request.maxTokens { body["max_tokens"] = maxTokens }
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
    }

    /// Whether an event payload is the stream's `[DONE]` marker.
    public static func isDone(_ data: String) -> Bool {
        data.trimmingCharacters(in: .whitespaces) == "[DONE]"
    }

    /// The events one streamed chunk carries. Tool calls come in pieces and
    /// are held in `assembler` until the chunk with the finish reason.
    public static func decodeChunk(_ data: String, into assembler: inout ToolCallAssembler) throws -> [ModelEvent] {
        if isDone(data) { return [] }
        guard let object = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else {
            throw ModelError.malformedReply
        }
        if let error = object["error"] {
            let message = (error as? [String: Any])?["message"] as? String ?? error as? String ?? "Unknown error"
            throw ModelError.serverError(message: message)
        }
        guard let choice = (object["choices"] as? [[String: Any]])?.first else { return [] }
        var events: [ModelEvent] = []
        if let delta = choice["delta"] as? [String: Any] {
            for key in ["reasoning", "reasoning_content"] {
                if let thinking = delta[key] as? String, !thinking.isEmpty {
                    events.append(.thinking(thinking))
                }
            }
            if let text = delta["content"] as? String, !text.isEmpty {
                events.append(.text(text))
            }
            for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                let function = call["function"] as? [String: Any]
                assembler.add(
                    index: call["index"] as? Int ?? 0,
                    id: call["id"] as? String,
                    name: function?["name"] as? String,
                    argumentsFragment: function?["arguments"] as? String)
            }
        }
        if let reason = choice["finish_reason"] as? String {
            events += assembler.finish()
            events.append(.done(finishReason(reason)))
        }
        return events
    }

    private static func finishReason(_ reason: String) -> ModelFinishReason {
        switch reason {
        case "stop": .stop
        case "length": .length
        case "tool_calls": .toolCalls
        default: .other(reason)
        }
    }

    private static func jsonObject(_ text: String) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) ?? [String: Any]()
    }
}

/// Gathers a streamed tool call, which arrives as an id and name followed by
/// fragments of its arguments, keyed by the call's index.
public struct ToolCallAssembler: Sendable {
    private struct Call {
        var id = ""
        var name = ""
        var arguments = ""
    }

    private var calls: [Int: Call] = [:]

    public init() {}

    public mutating func add(index: Int, id: String?, name: String?, argumentsFragment: String?) {
        var call = calls[index] ?? Call()
        if let id { call.id = id }
        if let name { call.name = name }
        if let argumentsFragment { call.arguments += argumentsFragment }
        calls[index] = call
    }

    /// The gathered calls in index order. Empties the assembler.
    public mutating func finish() -> [ModelEvent] {
        defer { calls.removeAll() }
        return calls.keys.sorted().map { index in
            let call = calls[index]!
            return .toolCall(id: call.id, name: call.name, arguments: call.arguments)
        }
    }
}
