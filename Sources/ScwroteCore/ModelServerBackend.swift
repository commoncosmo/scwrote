import Foundation

/// Streams chat replies from an OpenAI-style server (Ollama, llama.cpp, vLLM,
/// LM Studio) and lists the models it offers.
public final class ModelServerBackend: ModelBackend {
    public let partBudget = 3000

    private let address: ServerAddress
    private let model: String
    private let key: String?
    private let session: URLSession
    private let headerTimeout: TimeInterval
    private let idleTimeout: TimeInterval

    /// The most of an error response worth reading.
    private static let errorBodyLimit = 64 * 1024

    /// - Parameters:
    ///   - headerTimeout: how long the model list waits for the server's
    ///     response to begin.
    ///   - idleTimeout: the longest silence tolerated in a chat, its start
    ///     included: Ollama sends no headers until it has loaded the model.
    public init(
        address: ServerAddress, model: String, key: String?, session: URLSession = .shared,
        headerTimeout: TimeInterval = 10, idleTimeout: TimeInterval = 120
    ) {
        self.address = address
        self.model = model
        self.key = key
        self.session = session
        self.headerTimeout = headerTimeout
        self.idleTimeout = idleTimeout
    }

    // MARK: Streaming

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let watchdog = Watchdog(timeout: idleTimeout)
            let work = Task {
                do {
                    try await self.run(request, watchdog: watchdog, continuation: continuation)
                    continuation.finish()
                } catch {
                    if watchdog.hasExpired {
                        continuation.finish(throwing: ModelError.timedOut)
                    } else if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: self.mapped(error))
                    }
                }
                watchdog.stop()
            }
            watchdog.start { work.cancel() }
            continuation.onTermination = { _ in
                work.cancel()
                watchdog.stop()
            }
        }
    }

    private func run(
        _ request: ModelRequest, watchdog: Watchdog, continuation: AsyncThrowingStream<ModelEvent, Error>.Continuation
    ) async throws {
        var urlRequest = makeRequest(path: "chat/completions", method: "POST")
        urlRequest.httpBody = OpenAIChat.requestBody(model: model, request: request)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let (bytes, response) = try await session.bytes(for: urlRequest)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        watchdog.reset(timeout: idleTimeout)

        let contentType = http?.value(forHTTPHeaderField: "Content-Type")?.lowercased()
        let isStream = contentType?.contains("text/event-stream") ?? true
        guard (200..<300).contains(status), isStream else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= Self.errorBodyLimit { break }
            }
            if (200..<300).contains(status) {
                // Not a stream: a JSON error is shown as such, anything else is unusable.
                guard let message = Self.errorMessage(in: body) else { throw ModelError.malformedReply }
                throw ModelError.http(status: status, message: message)
            }
            throw error(status: status, body: body)
        }

        var parser = ServerSentEventParser()
        var assembler = ToolCallAssembler()
        var sawEvent = false
        for try await byte in bytes {
            watchdog.reset(timeout: idleTimeout)
            for data in parser.feed(CollectionOfOne(byte)) {
                sawEvent = true
                if OpenAIChat.isDone(data) { return }
                for event in try OpenAIChat.decodeChunk(data, into: &assembler) {
                    continuation.yield(event)
                }
            }
        }
        if !sawEvent { throw ModelError.malformedReply }
    }

    // MARK: Models

    /// The models the server offers, sorted by id. Ollama's `/api/tags` marks
    /// the ones it runs in the cloud; if that can't be read, none are cloud.
    public func models() async throws -> [ModelInfo] {
        let ids: [String]
        do {
            let data = try await fetch(makeRequest(path: "models", method: "GET", timeout: headerTimeout))
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let list = object?["data"] as? [[String: Any]] else { throw ModelError.malformedReply }
            ids = list.compactMap { $0["id"] as? String }
        } catch {
            throw mapped(error)
        }

        var cloud: Set<String> = []
        var tagsRequest = URLRequest(url: address.origin.appendingPathComponent("api/tags"))
        tagsRequest.timeoutInterval = headerTimeout
        applyKey(to: &tagsRequest)
        if let data = try? await fetch(tagsRequest),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = object["models"] as? [[String: Any]] {
            for entry in list {
                guard let remote = entry["remote_host"] as? String, !remote.isEmpty else { continue }
                for name in [entry["name"], entry["model"]].compactMap({ $0 as? String }) { cloud.insert(name) }
            }
        }
        return ids.sorted().map { ModelInfo(id: $0, isCloud: cloud.contains($0)) }
    }

    private func fetch(_ request: URLRequest) async throws -> Data {
        let watchdog = Watchdog(timeout: headerTimeout)
        let work = Task { try await session.data(for: request) }
        watchdog.start { work.cancel() }
        defer { watchdog.stop() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch {
            throw watchdog.hasExpired ? ModelError.timedOut : error
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw error(status: status, body: data.prefix(Self.errorBodyLimit))
        }
        return data
    }

    // MARK: Requests and errors

    private func makeRequest(path: String, method: String, timeout: TimeInterval? = nil) -> URLRequest {
        var request = URLRequest(url: address.baseURL.appendingPathComponent(path))
        request.httpMethod = method
        // The watchdog enforces the real timeouts; this only keeps URLSession's own from firing first.
        request.timeoutInterval = timeout ?? max(headerTimeout, idleTimeout) + 30
        applyKey(to: &request)
        return request
    }

    private func applyKey(to request: inout URLRequest) {
        if let key, !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
    }

    private func error(status: Int, body: some DataProtocol) -> ModelError {
        if status == 401 || status == 403 { return .keyRejected }
        let message = Self.errorMessage(in: body)
        if status == 404, let message, message.localizedCaseInsensitiveContains("model") {
            return .modelNotFound(model: Self.quotedName(in: message) ?? model, host: address.host)
        }
        return .http(status: status, message: message ?? "HTTP \(status)")
    }

    /// The `error.message` or `error` string of a JSON body, if it has one.
    private static func errorMessage(in body: some DataProtocol) -> String? {
        guard let top = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any] else { return nil }
        return (top["error"] as? [String: Any])?["message"] as? String ?? top["error"] as? String
    }

    /// The name inside the first pair of double quotes, as in `model "x" not found`.
    private static func quotedName(in message: String) -> String? {
        let parts = message.split(separator: "\"", omittingEmptySubsequences: false)
        guard parts.count >= 3, !parts[1].isEmpty else { return nil }
        return String(parts[1])
    }

    private func mapped(_ error: Error) -> Error {
        guard let urlError = error as? URLError else { return error }
        switch urlError.code {
        case .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .dnsLookupFailed:
            return ModelError.cantReach(hostAndPort: address.hostAndPort)
        case .timedOut:
            return ModelError.timedOut
        default:
            return error
        }
    }
}

/// Cancels a transfer that goes quiet: expires `timeout` seconds after the
/// last `reset`, and then runs the cancel closure it was started with.
private final class Watchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var deadline: Date
    private var expired = false
    private var stopped = false
    private var ticker: Task<Void, Never>?

    init(timeout: TimeInterval) {
        deadline = Date().addingTimeInterval(timeout)
    }

    var hasExpired: Bool { lock.withLock { expired } }

    func reset(timeout: TimeInterval) {
        lock.withLock { deadline = Date().addingTimeInterval(timeout) }
    }

    func start(cancelling cancel: @escaping @Sendable () -> Void) {
        let ticker = Task { [self] in
            while true {
                let wait = lock.withLock { stopped ? nil : deadline.timeIntervalSinceNow }
                guard let wait else { return }
                if wait <= 0 {
                    lock.withLock { expired = true }
                    cancel()
                    return
                }
                // The deadline moves as data arrives, so look again soon rather than sleep it out.
                try? await Task.sleep(for: .seconds(min(wait, 0.05)))
                if Task.isCancelled { return }
            }
        }
        lock.withLock { self.ticker = ticker }
    }

    func stop() {
        let ticker = lock.withLock { () -> Task<Void, Never>? in
            stopped = true
            return self.ticker
        }
        ticker?.cancel()
    }
}
