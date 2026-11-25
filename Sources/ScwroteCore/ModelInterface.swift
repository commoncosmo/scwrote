/// One message in a conversation with a model.
public struct ModelMessage: Equatable, Sendable {
    public enum Role: String, Equatable, Sendable {
        case system, user, assistant, tool
    }

    public let role: Role
    public let content: String
    /// For a `.tool` message, the id of the call it answers.
    public let toolCallID: String?

    public init(role: Role, content: String, toolCallID: String? = nil) {
        self.role = role
        self.content = content
        self.toolCallID = toolCallID
    }
}

/// A function the model may call. `parametersJSON` is a JSON Schema object.
public struct ModelTool: Equatable, Sendable {
    public let name: String
    public let description: String
    public let parametersJSON: String

    public init(name: String, description: String, parametersJSON: String) {
        self.name = name
        self.description = description
        self.parametersJSON = parametersJSON
    }
}

/// A JSON Schema the model's reply must follow.
public struct ModelResponseFormat: Equatable, Sendable {
    public let name: String
    public let schemaJSON: String

    public init(name: String, schemaJSON: String) {
        self.name = name
        self.schemaJSON = schemaJSON
    }
}

/// Everything a backend needs for one streamed completion.
public struct ModelRequest: Equatable, Sendable {
    public var messages: [ModelMessage]
    public var responseFormat: ModelResponseFormat?
    public var tools: [ModelTool]
    public var temperature: Double?
    /// False asks a reasoning model to skip its thinking, where it can.
    public var allowsThinking: Bool

    public init(
        messages: [ModelMessage],
        responseFormat: ModelResponseFormat? = nil,
        tools: [ModelTool] = [],
        temperature: Double? = nil,
        allowsThinking: Bool = true
    ) {
        self.messages = messages
        self.responseFormat = responseFormat
        self.tools = tools
        self.temperature = temperature
        self.allowsThinking = allowsThinking
    }
}

public enum ModelFinishReason: Equatable, Sendable {
    case stop, length, toolCalls
    case other(String)
}

/// One piece of a model's streamed reply.
public enum ModelEvent: Equatable, Sendable {
    case thinking(String)
    case text(String)
    case toolCall(id: String, name: String, arguments: String)
    case done(ModelFinishReason)
}

/// A failure talking to a model, with the text to show the user.
public enum ModelError: Error, Equatable, Sendable {
    case cantReach(hostAndPort: String)
    /// An error status, with the server's own message if it gave one.
    case http(status: Int, message: String?)
    /// An error the server reported in a successful reply (as a streamed event).
    case serverError(message: String)
    case modelNotFound(model: String, host: String)
    case keyRejected
    case cutOff
    case malformedReply
    case onDeviceUnavailable(reason: String)
    case timedOut
    case unsupportedSchema(String)

    public var message: String {
        switch self {
        case .cantReach(let hostAndPort):
            "Couldn't reach \(hostAndPort). Check the address in Settings, AI."
        case .http(let status, let message?):
            "The server answered \(status): \(message)"
        case .http(let status, nil):
            "The server answered \(status). Check the address in Settings, AI."
        case .serverError(let message):
            "The server reported an error: \(message)"
        case .modelNotFound(let model, let host):
            "The model \(model) isn't on \(host)."
        case .keyRejected:
            "The server rejected the key. Check it in Settings, AI."
        case .cutOff:
            "The model's reply was cut off or malformed. Its context may be too small for this part."
        case .malformedReply:
            "The model's reply wasn't in the expected form."
        case .onDeviceUnavailable(let reason):
            "On-device model unavailable: \(reason)"
        case .timedOut:
            "The model stopped responding."
        case .unsupportedSchema(let type):
            "Apple's model can't produce \(type) values."
        }
    }
}

/// A model a server offers.
public struct ModelInfo: Equatable, Sendable {
    public let id: String
    public let isCloud: Bool

    public init(id: String, isCloud: Bool) {
        self.id = id
        self.isCloud = isCloud
    }
}

/// Something that streams a model's reply to a request.
public protocol ModelBackend: Sendable {
    /// The most characters of document a single request should carry.
    var partBudget: Int { get }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error>
}
