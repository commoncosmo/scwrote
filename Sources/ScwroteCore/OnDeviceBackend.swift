#if canImport(FoundationModels)
import Foundation
import FoundationModels

/// Whether Apple's on-device model can be used, and if not, why, in words to show the user.
public enum OnDeviceAvailability: Equatable, Sendable {
    case available
    case unavailable(reason: String)
}

/// Streams replies from Apple's on-device model through Foundation Models, so
/// AI features work with no server.
public struct OnDeviceBackend: ModelBackend {
    /// Apple's model has a short context window; a part this size leaves room
    /// for the instructions and the reply.
    public let partBudget = 1500

    public init() {}

    /// Whether the system model is ready, with Apple's reason when it isn't.
    public static func availability() -> OnDeviceAvailability {
        switch SystemLanguageModel.default.availability {
        case .available:
            .available
        case .unavailable(let reason):
            .unavailable(reason: describe(reason))
        }
    }

    private static func describe(_ reason: SystemLanguageModel.Availability.UnavailableReason) -> String {
        switch reason {
        case .appleIntelligenceNotEnabled: "Apple Intelligence is turned off"
        case .deviceNotEligible: "This Mac can't run Apple's model"
        case .modelNotReady: "Apple's model is still downloading"
        @unknown default: String(describing: reason)
        }
    }

    // MARK: Streaming

    /// The first system message becomes the session's instructions; the other
    /// messages are joined into the prompt. Without a response format the reply
    /// streams as `.text` deltas; with one, the finished JSON arrives as a single
    /// `.text`. `allowsThinking` and `tools` are ignored.
    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                do {
                    try await Self.run(request, continuation: continuation)
                    continuation.yield(.done(.stop))
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: Self.map(error))
                    }
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    /// Words Apple's failures like the server backend's where scwrote has
    /// better advice: a full context window is a cut-off reply, a reply that
    /// doesn't parse is malformed, and missing model assets mean it is still
    /// downloading. Anything else stays as Apple's error.
    ///
    /// macOS 26 throws `LanguageModelSession.GenerationError`; macOS 27 throws
    /// `LanguageModelError`, `GeneratedContent.ParsingError` and
    /// `SystemLanguageModel.Error` instead, so both are handled. Those types
    /// exist only in the macOS 27 SDK, which ships with Swift 6.4; an older
    /// toolchain (CI's Xcode 26) compiles just the macOS 26 path.
    static func map(_ error: Error) -> Error {
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            switch error {
            case let error as LanguageModelError:
                if case .contextSizeExceeded = error { return ModelError.cutOff }
                return error
            case is GeneratedContent.ParsingError:
                return ModelError.malformedReply
            case let error as SystemLanguageModel.Error:
                if case .assetsUnavailable = error { return downloading }
                return error
            default:
                break
            }
        }
        #endif
        guard let error = error as? LanguageModelSession.GenerationError else { return error }
        switch error {
        case .exceededContextWindowSize: return ModelError.cutOff
        case .decodingFailure: return ModelError.malformedReply
        case .assetsUnavailable: return downloading
        default: return error
        }
    }

    private static var downloading: ModelError { .onDeviceUnavailable(reason: describe(.modelNotReady)) }

    private static func run(
        _ request: ModelRequest, continuation: AsyncThrowingStream<ModelEvent, Error>.Continuation
    ) async throws {
        if case .unavailable(let reason) = availability() {
            throw ModelError.onDeviceUnavailable(reason: reason)
        }
        var messages = request.messages
        let instructions = messages.firstIndex { $0.role == .system }.map { messages.remove(at: $0).content }
        let prompt = messages.map(\.content).joined(separator: "\n\n")
        let session = LanguageModelSession(instructions: instructions)
        let options = GenerationOptions(temperature: request.temperature)

        if let format = request.responseFormat {
            let schema = try generationSchema(fromJSON: format.schemaJSON)
            var last: GeneratedContent?
            for try await snapshot in session.streamResponse(
                to: prompt, schema: schema, includeSchemaInPrompt: true, options: options
            ) {
                last = snapshot.rawContent
            }
            guard let last, last.isComplete else { throw ModelError.malformedReply }
            continuation.yield(.text(last.jsonString))
        } else {
            var sent = ""
            for try await snapshot in session.streamResponse(to: prompt, options: options) {
                let new = delta(from: sent, to: snapshot.content)
                if !new.isEmpty { continuation.yield(.text(new)) }
                sent = snapshot.content
            }
        }
    }

    /// What `current` adds to `previous`. Snapshots grow by appending, so this
    /// is normally the suffix past `previous`; it is compared by Unicode scalar
    /// so that a combining mark joining the last character still counts as new.
    static func delta(from previous: String, to current: String) -> String {
        let old = previous.unicodeScalars
        let new = current.unicodeScalars
        var i = old.startIndex
        var j = new.startIndex
        while i < old.endIndex, j < new.endIndex, old[i] == new[j] {
            old.formIndex(after: &i)
            new.formIndex(after: &j)
        }
        return String(new[j...])
    }

    // MARK: Schemas

    /// Converts a JSON Schema into a schema for guided generation. Supports
    /// `object` (with `properties` and `required`), `array` (with `items`) and
    /// `string`; any other type throws `ModelError.unsupportedSchema`.
    ///
    /// The model fills properties in order, and JSON objects don't keep theirs,
    /// so required properties come first in the order `required` lists them,
    /// then the optional ones by name.
    public static func generationSchema(fromJSON schemaJSON: String) throws -> GenerationSchema {
        let object = try JSONSerialization.jsonObject(with: Data(schemaJSON.utf8))
        guard let root = object as? [String: Any] else { throw ModelError.unsupportedSchema("non-object schema") }
        return try GenerationSchema(root: dynamicSchema(root, name: "Response"), dependencies: [])
    }

    /// `name` names object schemas, which Foundation Models requires to be unique.
    private static func dynamicSchema(_ node: [String: Any], name: String) throws -> DynamicGenerationSchema {
        let description = node["description"] as? String
        switch node["type"] as? String {
        case "string":
            return DynamicGenerationSchema(type: String.self)
        case "array":
            guard let items = node["items"] as? [String: Any] else { throw ModelError.unsupportedSchema("untyped") }
            return DynamicGenerationSchema(arrayOf: try dynamicSchema(items, name: name + "Item"))
        case "object":
            let properties = node["properties"] as? [String: Any] ?? [:]
            let required = (node["required"] as? [String] ?? []).filter { properties[$0] != nil }
            let optional = properties.keys.filter { !required.contains($0) }.sorted()
            let built = try (required + optional).map { key in
                let child = properties[key] as? [String: Any] ?? [:]
                return DynamicGenerationSchema.Property(
                    name: key, description: child["description"] as? String,
                    schema: try dynamicSchema(child, name: name + "_" + key),
                    isOptional: !required.contains(key))
            }
            return DynamicGenerationSchema(name: name, description: description, properties: built)
        default:
            throw ModelError.unsupportedSchema(typeName(node["type"]))
        }
    }

    private static func typeName(_ type: Any?) -> String {
        switch type {
        case let name as String: name
        case let names as [String]: names.joined(separator: " or ")
        default: "untyped"
        }
    }
}
#endif
