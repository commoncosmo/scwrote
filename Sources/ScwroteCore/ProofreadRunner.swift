import Foundation

/// Proofreads parts one at a time, in order, and reports progress and placed
/// suggestions as `ProofreadEvent`s for `ProofreadState`.
public struct ProofreadRunner: Sendable {
    private let backend: any ModelBackend
    private let allowsThinking: Bool

    public init(backend: any ModelBackend, allowsThinking: Bool) {
        self.backend = backend
        self.allowsThinking = allowsThinking
    }

    /// For each part: `.thinking` when its request goes out, `.partStarted`
    /// when its reply text begins, `.placed` when the reply is read. Then
    /// `.finished`. A reply that runs too long is asked for once more. `source` is the whole text the parts were cut from, for
    /// `SuggestionPlacement`. An error ends the stream with `.failed` and its message,
    /// and no later part is sent. Suggestion ids increase across parts.
    ///
    /// Cancelling the consuming task stops the request in flight and ends the
    /// stream without `.failed` or `.finished`. A request the backend
    /// cancels on its own is a failure, so the run always ends visibly.
    public func run(parts: [ProofreadPart], source: String) -> AsyncStream<ProofreadEvent> {
        AsyncStream { continuation in
            let task = Task {
                await proofread(parts, source: source, into: continuation)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func proofread(
        _ parts: [ProofreadPart], source: String, into continuation: AsyncStream<ProofreadEvent>.Continuation
    ) async {
        var nextID = 1
        for (index, part) in parts.enumerated() {
            if Task.isCancelled { return }
            let number = index + 1
            continuation.yield(.thinking(part: number, of: parts.count))
            do {
                let edits: [ProposedEdit]
                do {
                    edits = try await ask(part, number: number, of: parts.count, into: continuation)
                } catch ModelError.ranTooLong {
                    // A runaway reply is usually a fluke; ask once more.
                    if Task.isCancelled { return }
                    edits = try await ask(part, number: number, of: parts.count, into: continuation)
                }
                if Task.isCancelled { return }
                let (kept, dropped) = SuggestionPlacement.place(edits, in: part, source: source, firstID: nextID)
                nextID += kept.count
                continuation.yield(.placed(kept, dropped: dropped))
            } catch {
                if Task.isCancelled { return }
                continuation.yield(.failed(Self.message(for: error)))
                return
            }
        }
        continuation.yield(.finished)
    }

    /// Sends one part and reads the edits from its reply. `.partStarted` comes
    /// with the first reply text. A cancelled stream ends early without an
    /// error, so what came is partial: the caller checks for cancellation
    /// before using the edits.
    private func ask(
        _ part: ProofreadPart, number: Int, of count: Int, into continuation: AsyncStream<ProofreadEvent>.Continuation
    ) async throws -> [ProposedEdit] {
        var reply = ""
        var finish = ModelFinishReason.stop
        var started = false
        for try await event in backend.stream(ProofreadRequest.make(for: part, allowsThinking: allowsThinking)) {
            switch event {
            case .text(let text):
                if !started {
                    started = true
                    continuation.yield(.partStarted(number, of: count))
                }
                reply += text
            case .done(let reason):
                finish = reason
            case .thinking, .toolCall:
                break
            }
        }
        if Task.isCancelled { return [] }
        return try ProofreadRequest.parseEdits(reply, finish: finish)
    }

    /// The text to show for a failure: a `ModelError`'s own wording, a plain
    /// line for a cancellation the user didn't ask for, else the error's
    /// description.
    private static func message(for error: any Error) -> String {
        if let error = error as? ModelError { return error.message }
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            return "The request was cancelled."
        }
        return error.localizedDescription
    }
}
