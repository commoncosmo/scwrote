import Foundation
import Synchronization
import Testing
@testable import ScwroteCore

/// A backend scripted per request: the first request gets the first script,
/// and so on. It records the requests and notices when a stream is stopped.
private final class FakeBackend: ModelBackend {
    enum Script: Sendable {
        /// Yields the events, then finishes.
        case events([ModelEvent])
        /// Throws the error at once.
        case fails(any Error)
        /// Yields the events, then never finishes.
        case hangs([ModelEvent])
        /// Yields the events, then waits, throwing `CancellationError` in the
        /// consumer's task when it is cancelled (as a URL load does).
        case throwsWhenCancelled([ModelEvent])
    }

    private final class Queue: Sendable {
        let events: Mutex<[ModelEvent]>
        init(_ events: [ModelEvent]) { self.events = Mutex(events) }
    }

    private struct Record {
        var requests: [ModelRequest] = []
        var terminatedEarly = false
    }

    let partBudget = 100
    private let scripts: [Script]
    private let record = Mutex(Record())

    init(_ scripts: [Script]) { self.scripts = scripts }

    var requests: [ModelRequest] { record.withLock { $0.requests } }
    var wasTerminatedEarly: Bool { record.withLock { $0.terminatedEarly } }

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let index = record.withLock { r in
            r.requests.append(request)
            return r.requests.count - 1
        }
        let script = index < scripts.count ? scripts[index] : .fails(ModelError.malformedReply)
        if case .throwsWhenCancelled(let events) = script {
            let queue = Queue(events)
            return AsyncThrowingStream(unfolding: {
                if let event = queue.events.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return event }
                try await Task.sleep(for: .seconds(60))
                return nil
            })
        }
        return AsyncThrowingStream { continuation in
            switch script {
            case .events(let events):
                for event in events { continuation.yield(event) }
                continuation.finish()
            case .fails(let error):
                continuation.finish(throwing: error)
            case .throwsWhenCancelled:
                continuation.finish()
            case .hangs(let events):
                continuation.onTermination = { termination in
                    if case .cancelled = termination { self.record.withLock { $0.terminatedEarly = true } }
                }
                for event in events { continuation.yield(event) }
            }
        }
    }
}

struct ProofreadRunnerTests {
    private func reply(_ edits: [(String, String)]) -> [ModelEvent] {
        let items = edits.map { #"{"original":"\#($0.0)","replacement":"\#($0.1)","reason":"Spelling."}"# }
        return [.text(#"{"edits":["# + items.joined(separator: ",")), .text("]}"), .done(.stop)]
    }

    private func collect(_ runner: ProofreadRunner, _ parts: [ProofreadPart], source: String = "")
        async -> [ProofreadEvent]
    {
        var events: [ProofreadEvent] = []
        for await event in runner.run(parts: parts, source: source) { events.append(event) }
        return events
    }

    @Test func runsPartsInOrderAndPlacesSuggestions() async {
        let first = ProofreadPart(text: "I saw teh cat.", startOffset: 0, protectedOffsets: [])
        let second = ProofreadPart(text: "It sat on teh mat.", startOffset: 16, protectedOffsets: [])
        let backend = FakeBackend([
            .events(reply([("teh", "the")])),
            .events(reply([("teh mat", "the mat"), ("nowhere", "here")])),
        ])
        let events = await collect(
            ProofreadRunner(backend: backend, allowsThinking: false), [first, second],
            source: "I saw teh cat.\n\nIt sat on teh mat.")

        #expect(events == [
            .thinking(part: 1, of: 2),
            .partStarted(1, of: 2),
            // The second part's "teh" is nearby in the source: not searched for.
            .placed([Suggestion(id: 1, range: 6..<9, original: "teh", replacement: "the", reason: "Spelling.",
                                searchable: false)],
                    dropped: 0),
            .thinking(part: 2, of: 2),
            .partStarted(2, of: 2),
            .placed([Suggestion(id: 2, range: 26..<33, original: "teh mat", replacement: "the mat",
                                reason: "Spelling.")],
                    dropped: 1),
            .finished,
        ])
        #expect(backend.requests == [
            ProofreadRequest.make(for: first, allowsThinking: false),
            ProofreadRequest.make(for: second, allowsThinking: false),
        ])
    }

    @Test func reportsThinkingBeforeText() async {
        let part = ProofreadPart(text: "Fine text.", startOffset: 0, protectedOffsets: [])
        let backend = FakeBackend([
            .events([.thinking("Let me"), .thinking(" look."), .text(#"{"edits""#), .text(":[]}"), .done(.stop)]),
        ])
        let events = await collect(ProofreadRunner(backend: backend, allowsThinking: true), [part])

        #expect(events == [.thinking(part: 1, of: 1), .partStarted(1, of: 1), .placed([], dropped: 0), .finished])
        #expect(backend.requests.map(\.allowsThinking) == [true])
    }

    @Test func aReplyWithNoDoneCountsAsStopped() async {
        let part = ProofreadPart(text: "Fine text.", startOffset: 0, protectedOffsets: [])
        let backend = FakeBackend([.events([.text(#"{"edits":[]}"#)])])
        let events = await collect(ProofreadRunner(backend: backend, allowsThinking: true), [part])

        #expect(events.suffix(2) == [.placed([], dropped: 0), .finished])
    }

    @Test func stopsAtTheFirstFailure() async {
        let parts = (0..<3).map { ProofreadPart(text: "Part \($0) has teh typo.", startOffset: $0 * 30, protectedOffsets: []) }
        let backend = FakeBackend([
            .events(reply([("teh", "the")])),
            .fails(ModelError.cantReach(hostAndPort: "jethro:11434")),
            .events(reply([("teh", "the")])),
        ])
        let events = await collect(ProofreadRunner(backend: backend, allowsThinking: true), parts)

        #expect(events.last == .failed("Couldn't reach jethro:11434. Check the address in Settings, AI."))
        #expect(!events.contains(.finished))
        #expect(events.contains(.thinking(part: 2, of: 3)))
        #expect(backend.requests.count == 2)
    }

    @Test func aReplyThatCantBeReadFails() async {
        let part = ProofreadPart(text: "Fine text.", startOffset: 0, protectedOffsets: [])
        let cutOff = FakeBackend([.fails(ModelError.cutOff)])
        #expect(await collect(ProofreadRunner(backend: cutOff, allowsThinking: true), [part]).last
            == .failed(ModelError.cutOff.message))

        let malformed = FakeBackend([.events([.text("Sure! Here are the edits."), .done(.stop)])])
        #expect(await collect(ProofreadRunner(backend: malformed, allowsThinking: true), [part]).last
            == .failed(ModelError.malformedReply.message))
    }

    /// A model at a high temperature sometimes repeats itself until its reply
    /// is stopped; asked again, it usually finishes.
    @Test func aPartThatRunsTooLongIsAskedOnceMore() async {
        let parts = [
            ProofreadPart(text: "I saw teh cat.", startOffset: 0, protectedOffsets: []),
            ProofreadPart(text: "It sat on teh mat.", startOffset: 16, protectedOffsets: []),
        ]
        let runaway: [ModelEvent] = [.text(#"{"edits":[{"original":"teh","#), .done(.length)]
        let backend = FakeBackend([
            .events(runaway),
            .events(reply([("I saw teh", "I saw the")])),
            .events(reply([("on teh", "on the")])),
        ])
        let events = await collect(
            ProofreadRunner(backend: backend, allowsThinking: true), parts, source: "I saw teh cat.\n\nIt sat on teh mat.")

        #expect(events.last == .finished)
        #expect(backend.requests.count == 3)
        #expect(backend.requests[0] == backend.requests[1])
        let placed = events.compactMap { event -> Int? in
            if case .placed(let kept, _) = event { kept.count } else { nil }
        }
        #expect(placed == [1, 1])
    }

    @Test func aPartThatRunsTooLongTwiceFails() async {
        let parts = (0..<2).map { ProofreadPart(text: "Part \($0) has teh typo.", startOffset: $0 * 30, protectedOffsets: []) }
        let runaway: [ModelEvent] = [.text(#"{"edits":["#), .done(.length)]
        let backend = FakeBackend([.events(runaway), .events(runaway), .events(reply([("teh", "the")]))])
        let events = await collect(ProofreadRunner(backend: backend, allowsThinking: true), parts)

        #expect(events.last == .failed(ModelError.ranTooLong.message))
        #expect(backend.requests.count == 2)
    }

    @Test func anyOtherErrorShowsItsDescription() async {
        struct Broken: LocalizedError { var errorDescription: String? { "The pipe broke." } }
        let part = ProofreadPart(text: "Fine text.", startOffset: 0, protectedOffsets: [])
        let backend = FakeBackend([.fails(Broken())])
        #expect(await collect(ProofreadRunner(backend: backend, allowsThinking: true), [part]).last
            == .failed("The pipe broke."))
    }

    /// A backend that gives up on its own (an invalidated session, say) ends
    /// the run as a failure, so the panel never waits forever.
    @Test func aCancellationNobodyAskedForFails() async {
        let part = ProofreadPart(text: "Fine text.", startOffset: 0, protectedOffsets: [])
        for error in [CancellationError() as any Error, URLError(.cancelled)] {
            let backend = FakeBackend([.fails(error)])
            #expect(await collect(ProofreadRunner(backend: backend, allowsThinking: true), [part])
                == [.thinking(part: 1, of: 1), .failed("The request was cancelled.")])
        }
    }

    @Test func cancellingWhileTheBackendThrowsEndsQuietly() async {
        let parts = (0..<2).map { ProofreadPart(text: "Part \($0).", startOffset: $0 * 10, protectedOffsets: []) }
        let backend = FakeBackend([.throwsWhenCancelled([.text(#"{"edits""#)]), .events(reply([]))])
        let runner = ProofreadRunner(backend: backend, allowsThinking: true)
        let (started, startedContinuation) = AsyncStream.makeStream(of: Void.self)

        let consumer = Task {
            var events: [ProofreadEvent] = []
            for await event in runner.run(parts: parts, source: "") {
                events.append(event)
                if case .partStarted = event { startedContinuation.yield() }
            }
            return events
        }
        for await _ in started { break }
        consumer.cancel()
        #expect(await consumer.value == [.thinking(part: 1, of: 2), .partStarted(1, of: 2)])
        #expect(backend.requests.count == 1)
    }

    @Test func runWithNoPartsFinishesWithoutCallingTheModel() async {
        let backend = FakeBackend([])
        #expect(await collect(ProofreadRunner(backend: backend, allowsThinking: true), []) == [.finished])
        #expect(backend.requests.isEmpty)
    }

    @Test func cancellingStopsTheBackendStream() async throws {
        let parts = (0..<2).map { ProofreadPart(text: "Part \($0).", startOffset: $0 * 10, protectedOffsets: []) }
        let backend = FakeBackend([.hangs([.text(#"{"edits""#)]), .events(reply([]))])
        let runner = ProofreadRunner(backend: backend, allowsThinking: true)
        let (started, startedContinuation) = AsyncStream.makeStream(of: Void.self)

        let consumer = Task {
            var events: [ProofreadEvent] = []
            for await event in runner.run(parts: parts, source: "") {
                events.append(event)
                if case .partStarted = event { startedContinuation.yield() }
            }
            return events
        }
        for await _ in started { break }
        consumer.cancel()
        let events = await consumer.value

        let deadline = ContinuousClock.now + .seconds(2)
        while !backend.wasTerminatedEarly, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(backend.wasTerminatedEarly)
        #expect(events == [.thinking(part: 1, of: 2), .partStarted(1, of: 2)])
        try await Task.sleep(for: .milliseconds(50))
        #expect(backend.requests.count == 1)
    }
}
