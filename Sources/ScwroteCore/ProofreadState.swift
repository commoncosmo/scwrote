/// Something that happened to a proofreading run or in its panel.
public enum ProofreadEvent: Equatable, Sendable {
    /// A part's request went out; nothing but reasoning has come back yet.
    case thinking(part: Int, of: Int)
    /// The part's reply text began.
    case partStarted(Int, of: Int)
    /// A part's suggestions, in document order, and how many edits couldn't be placed.
    case placed([Suggestion], dropped: Int)
    /// The run stopped on an error; the text to show the user.
    case failed(String)
    case finished
    /// The user cancelled the run (Esc while it is going).
    case cancel
    case moveDown, moveUp, accept, skip, acceptAll
    /// The user picked the item at this index in `items` (a click).
    case select(Int)
    /// The window made these suggestions' edits.
    case accepted(ids: [Int])
    /// The window couldn't find these suggestions' text again.
    case outOfDate(ids: [Int])
}

/// What the panel's host must do after the state changed.
public enum ProofreadEffect: Equatable, Sendable {
    case none
    /// Move nvim's cursor to the suggestion.
    case showSuggestion(Suggestion)
    /// Make these edits in the buffer (one undo step), then answer with
    /// `.accepted(ids:)` or `.outOfDate(ids:)`.
    case applyEdits([Suggestion])
    /// Stop the running request.
    case cancelRun
}

/// The proofreading panel's state: the run's progress and the suggestions
/// with what the user did to each. Pure state driven by the run's events and
/// the panel's keys; the panel only draws it.
public struct ProofreadState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// No backend is set up; what to set up.
        case needsSetup(String)
        case thinking(part: Int, of: Int)
        case running(part: Int, of: Int)
        case finished
        case cancelled
        /// The message to show.
        case failed(String)

        /// A part is being proofread: Esc and Cancel stop it.
        public var isRunning: Bool {
            switch self {
            case .thinking, .running: true
            case .needsSetup, .finished, .cancelled, .failed: false
            }
        }
    }

    public enum Status: Equatable, Sendable {
        case pending, accepted, skipped, outOfDate
    }

    public struct Item: Equatable, Sendable {
        /// Its range moves as accepted edits before it change the text's length.
        public internal(set) var suggestion: Suggestion
        public internal(set) var status: Status
    }

    public let fileName: String
    /// Where the text went: "granite4.2:8b on jethro", "On-device".
    public let destination: String
    public private(set) var phase: Phase
    /// In document order.
    public private(set) var items: [Item] = []
    /// The index in `items` of the selected suggestion.
    public private(set) var selected: Int?
    /// How many edits couldn't be placed.
    public private(set) var dropped = 0

    /// A run about to start begins at `.thinking(part: 1, of: parts)`; with no
    /// backend set up, `.needsSetup`.
    public init(fileName: String, destination: String, phase: Phase) {
        self.fileName = fileName
        self.destination = destination
        self.phase = phase
    }

    public var statusLine: String {
        switch phase {
        case .needsSetup(let message), .failed(let message): message
        case .thinking: "Thinking…"
        case .running(let part, let count): "Part \(part) of \(count)"
        case .finished:
            items.isEmpty ? "No suggestions." : tally
        case .cancelled:
            items.isEmpty ? "Cancelled." : "Cancelled. \(tally)"
        }
    }

    /// "3 suggestions, 1 accepted".
    private var tally: String {
        "\(Self.count(items.count, "suggestion")), \(items.count { $0.status == .accepted }) accepted"
    }

    public var droppedLine: String? {
        dropped == 0 ? nil : "\(Self.count(dropped, "suggestion")) couldn't be placed"
    }

    private static func count(_ n: Int, _ noun: String) -> String {
        n == 1 ? "1 \(noun)" : "\(n) \(noun)s"
    }

    public mutating func apply(_ event: ProofreadEvent) -> ProofreadEffect {
        switch event {
        case .thinking, .partStarted, .placed, .failed, .finished:
            // Events from a run that already ended (cancelled) change nothing.
            guard phase.isRunning else { return .none }
            return applyRun(event)

        case .cancel:
            guard phase.isRunning else { return .none }
            phase = .cancelled
            return .cancelRun

        case .moveDown:
            return select(selected.map { min($0 + 1, items.count - 1) } ?? 0)

        case .moveUp:
            return select(selected.map { max($0 - 1, 0) } ?? 0)

        case .select(let index):
            return select(index)

        case .accept:
            guard let selected, [.pending, .skipped].contains(items[selected].status) else { return .none }
            return .applyEdits([items[selected].suggestion])

        case .skip:
            guard let selected, items[selected].status == .pending else { return .none }
            items[selected].status = .skipped
            return selectNextPending()

        case .acceptAll:
            let pending = items.filter { $0.status == .pending }.map(\.suggestion)
            return pending.isEmpty ? .none : .applyEdits(pending)

        case .accepted(let ids):
            let changed = mark(ids, .accepted)
            shiftRanges(after: changed)
            guard let selected, changed.contains(selected) else { return .none }
            return selectNextPending()

        case .outOfDate(let ids):
            _ = mark(ids, .outOfDate)
            return .none
        }
    }

    private mutating func applyRun(_ event: ProofreadEvent) -> ProofreadEffect {
        switch event {
        case .thinking(let part, let count):
            phase = .thinking(part: part, of: count)
        case .partStarted(let part, let count):
            phase = .running(part: part, of: count)
        case .placed(let suggestions, let droppedHere):
            dropped += droppedHere
            items += suggestions.map { Item(suggestion: $0, status: .pending) }
            if selected == nil, !items.isEmpty { return select(0) }
        case .failed(let message):
            phase = .failed(message)
        case .finished:
            phase = .finished
        default:
            break
        }
        return .none
    }

    /// Selects the item at `index`, if it exists and isn't already selected.
    private mutating func select(_ index: Int) -> ProofreadEffect {
        guard items.indices.contains(index), index != selected else { return .none }
        selected = index
        return .showSuggestion(items[index].suggestion)
    }

    /// The first pending item after the selection, else the first before it;
    /// with none, the selection stays.
    private mutating func selectNextPending() -> ProofreadEffect {
        guard let selected else { return .none }
        let order = Array(items.indices.dropFirst(selected + 1)) + Array(items.indices.prefix(selected))
        guard let next = order.first(where: { items[$0].status == .pending }) else { return .none }
        return select(next)
    }

    /// The window made the edits of the items at these indices: each one that
    /// changed the text's length moves the remembered ranges of the items
    /// starting at or after its end by as much, so they're found where they
    /// now are. A range that ends up wrong (the user undid an edit) only
    /// sends relocation back to searching.
    private mutating func shiftRanges(after accepted: [Int]) {
        let edits = accepted.map { items[$0].suggestion }.sorted { $0.range.lowerBound < $1.range.lowerBound }
        for edit in edits.reversed() {
            let delta = edit.replacement.utf16.count - edit.original.utf16.count
            guard delta != 0 else { continue }
            for i in items.indices where items[i].suggestion.range.lowerBound >= edit.range.upperBound {
                let s = items[i].suggestion
                items[i].suggestion = Suggestion(
                    id: s.id, range: (s.range.lowerBound + delta)..<(s.range.upperBound + delta),
                    original: s.original, replacement: s.replacement, reason: s.reason, searchable: s.searchable)
            }
        }
    }

    /// Sets the status of the pending or skipped items with these ids; returns
    /// the indices that changed. Accepted and out-of-date items stay as they are.
    private mutating func mark(_ ids: [Int], _ status: Status) -> [Int] {
        let wanted = Set(ids)
        var changed: [Int] = []
        for i in items.indices
        where wanted.contains(items[i].suggestion.id) && [.pending, .skipped].contains(items[i].status) {
            items[i].status = status
            changed.append(i)
        }
        return changed
    }
}
