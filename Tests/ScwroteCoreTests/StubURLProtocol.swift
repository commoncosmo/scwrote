import Foundation

/// A canned server for URLSession tests: serves a status, headers and body
/// chunks with optional delays, records requests, and records `stopLoading()`.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    enum Step {
        case data(Data)
        case pause(TimeInterval)
    }

    struct Reply {
        var status = 200
        var headers: [String: String] = ["Content-Type": "text/event-stream"]
        var headerDelay: TimeInterval = 0
        var steps: [Step] = []
        var failure: URLError.Code?

        static func body(_ text: String, status: Int = 200, contentType: String = "application/json") -> Reply {
            Reply(status: status, headers: ["Content-Type": contentType], steps: [.data(Data(text.utf8))])
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: Reply] = [:]
    nonisolated(unsafe) private static var seen: [URLRequest] = []
    nonisolated(unsafe) private static var stops = 0

    /// Clears everything and serves `routes`, keyed by URL path.
    static func reset(_ routes: [String: Reply]) {
        lock.withLock {
            replies = routes
            seen = []
            stops = 0
        }
    }

    static var requests: [URLRequest] { lock.withLock { seen } }
    static var stopCount: Int { lock.withLock { stops } }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private let stopped = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let reply = Self.lock.withLock { () -> Reply? in
            Self.seen.append(request)
            return Self.replies[request.url?.path ?? ""]
        } ?? Reply.body("{}", status: 404)
        DispatchQueue.global().async { [self] in
            guard wait(reply.headerDelay) else { return }
            if let failure = reply.failure {
                client?.urlProtocol(self, didFailWithError: URLError(failure))
                return
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for step in reply.steps {
                switch step {
                case .data(let data):
                    guard !stoppedNow else { return }
                    client?.urlProtocol(self, didLoad: data)
                case .pause(let seconds):
                    guard wait(seconds) else { return }
                }
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        stopped.withLock { isStopped = true }
        Self.lock.withLock { Self.stops += 1 }
    }

    private var stoppedNow: Bool { stopped.withLock { isStopped } }

    /// Sleeps in slices; false when the transfer was stopped meanwhile.
    private func wait(_ seconds: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if stoppedNow { return false }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return !stoppedNow
    }
}
