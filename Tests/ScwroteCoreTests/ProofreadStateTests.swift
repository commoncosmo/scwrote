import Testing
@testable import ScwroteCore

struct ProofreadStateTests {
    private func suggestion(_ id: Int) -> Suggestion {
        Suggestion(id: id, range: (id * 10)..<(id * 10 + 3), original: "teh", replacement: "the", reason: "Spelling.")
    }

    private func running(parts: Int = 2) -> ProofreadState {
        ProofreadState(fileName: "notes.md", destination: "granite4.2:8b on jethro",
                       phase: .thinking(part: 1, of: parts))
    }

    private func statuses(_ state: ProofreadState) -> [ProofreadState.Status] {
        state.items.map(\.status)
    }

    @Test func statusLinesThroughARun() {
        var state = running(parts: 5)
        #expect(state.statusLine == "Thinking…")
        #expect(state.apply(.partStarted(1, of: 5)) == .none)
        #expect(state.statusLine == "Part 1 of 5")
        #expect(state.apply(.placed((1...7).map(suggestion), dropped: 0)) == .showSuggestion(suggestion(1)))
        #expect(state.selected == 0)
        _ = state.apply(.thinking(part: 2, of: 5))
        #expect(state.phase == .thinking(part: 2, of: 5))
        #expect(state.statusLine == "Thinking…")
        _ = state.apply(.partStarted(2, of: 5))
        #expect(state.statusLine == "Part 2 of 5")
        #expect(state.apply(.placed((8...12).map(suggestion), dropped: 0)) == .none)
        #expect(state.selected == 0)
        for id in [1, 4, 9] { _ = state.apply(.accepted(ids: [id])) }
        _ = state.apply(.finished)
        #expect(state.phase == .finished)
        #expect(state.statusLine == "12 suggestions, 3 accepted")
    }

    /// A click on a row selects it, and nvim's cursor goes there.
    @Test func selectPicksARow() {
        var state = running()
        #expect(state.apply(.select(1)) == .none) // no rows yet
        _ = state.apply(.placed((1...3).map(suggestion), dropped: 0))
        #expect(state.apply(.select(2)) == .showSuggestion(suggestion(3)))
        #expect(state.selected == 2)
        #expect(state.apply(.select(2)) == .none)
        #expect(state.apply(.select(3)) == .none)
        #expect(state.apply(.select(-1)) == .none)
        #expect(state.selected == 2)
        #expect(state.apply(.accept) == .applyEdits([suggestion(3)]))
    }

    @Test func noSuggestionsLine() {
        var state = running()
        _ = state.apply(.placed([], dropped: 0))
        #expect(state.apply(.finished) == .none)
        #expect(state.statusLine == "No suggestions.")
        #expect(state.selected == nil)

        var one = running()
        _ = one.apply(.placed([suggestion(1)], dropped: 0))
        _ = one.apply(.finished)
        #expect(one.statusLine == "1 suggestion, 0 accepted")
    }

    @Test func droppedLines() {
        var state = running()
        #expect(state.droppedLine == nil)
        _ = state.apply(.placed([suggestion(1)], dropped: 1))
        #expect(state.droppedLine == "1 suggestion couldn't be placed")
        _ = state.apply(.placed([], dropped: 1))
        #expect(state.dropped == 2)
        #expect(state.droppedLine == "2 suggestions couldn't be placed")
    }

    @Test func needsSetupShowsWhatToSetUp() {
        var state = ProofreadState(fileName: "notes.md", destination: "",
                                   phase: .needsSetup("Choose a model in Settings, AI."))
        #expect(state.statusLine == "Choose a model in Settings, AI.")
        #expect(state.apply(.cancel) == .none)
        #expect(state.apply(.accept) == .none)
    }

    @Test func movingGoesThroughEveryItemAndStopsAtTheEnds() {
        var state = running()
        _ = state.apply(.placed([suggestion(1), suggestion(2), suggestion(3)], dropped: 0))
        _ = state.apply(.skip)
        #expect(state.selected == 1)
        #expect(state.apply(.moveUp) == .showSuggestion(suggestion(1)))
        #expect(state.selected == 0)
        #expect(state.apply(.moveUp) == .none)
        #expect(state.selected == 0)
        #expect(state.apply(.moveDown) == .showSuggestion(suggestion(2)))
        #expect(state.apply(.moveDown) == .showSuggestion(suggestion(3)))
        #expect(state.apply(.moveDown) == .none)
        #expect(state.selected == 2)
    }

    @Test func acceptAppliesThenMarksAccepted() {
        var state = running()
        _ = state.apply(.placed([suggestion(1), suggestion(2), suggestion(3)], dropped: 0))
        #expect(state.apply(.accept) == .applyEdits([suggestion(1)]))
        #expect(statuses(state) == [.pending, .pending, .pending])
        #expect(state.apply(.accepted(ids: [1])) == .showSuggestion(suggestion(2)))
        #expect(statuses(state) == [.accepted, .pending, .pending])
        #expect(state.selected == 1)
        #expect(state.apply(.skip) == .showSuggestion(suggestion(3)))
        #expect(statuses(state) == [.accepted, .skipped, .pending])
        // The last pending one: nothing after it, so the selection stays.
        _ = state.apply(.accept)
        #expect(state.apply(.accepted(ids: [3])) == .none)
        #expect(state.selected == 2)
        // Already accepted: no second edit.
        #expect(state.apply(.accept) == .none)
        // A skipped one can still be accepted on purpose.
        _ = state.apply(.moveUp)
        #expect(state.apply(.accept) == .applyEdits([suggestion(2)]))
    }

    @Test func skipMovesToTheNextPendingOne() {
        var state = running()
        _ = state.apply(.placed([suggestion(1), suggestion(2), suggestion(3)], dropped: 0))
        _ = state.apply(.moveDown)
        _ = state.apply(.accepted(ids: [3]))
        // Nothing pending after the selection: the first pending one before it.
        #expect(state.apply(.skip) == .showSuggestion(suggestion(1)))
        #expect(state.selected == 0)
    }

    @Test func acceptAllAppliesEveryPendingOneAtOnce() {
        var state = running()
        _ = state.apply(.placed([suggestion(1), suggestion(2)], dropped: 0))
        _ = state.apply(.placed([suggestion(3), suggestion(4)], dropped: 0))
        _ = state.apply(.moveDown)
        _ = state.apply(.skip)
        _ = state.apply(.outOfDate(ids: [4]))
        #expect(state.apply(.acceptAll) == .applyEdits([suggestion(1), suggestion(3)]))
        _ = state.apply(.accepted(ids: [1, 3]))
        #expect(statuses(state) == [.accepted, .skipped, .accepted, .outOfDate])
        #expect(state.apply(.acceptAll) == .none)
    }

    @Test func outOfDateCantBeAcceptedAgain() {
        var state = running()
        _ = state.apply(.placed([suggestion(1), suggestion(2)], dropped: 0))
        #expect(state.apply(.accept) == .applyEdits([suggestion(1)]))
        #expect(state.apply(.outOfDate(ids: [1])) == .none)
        #expect(statuses(state) == [.outOfDate, .pending])
        #expect(state.selected == 0)
        #expect(state.apply(.accept) == .none)
        #expect(state.apply(.skip) == .none)
        #expect(state.apply(.accepted(ids: [1])) == .none)
        #expect(statuses(state) == [.outOfDate, .pending])
    }

    @Test func cancelKeepsWhatIsShown() {
        var state = running(parts: 3)
        _ = state.apply(.partStarted(1, of: 3))
        _ = state.apply(.placed([suggestion(1), suggestion(2)], dropped: 1))
        _ = state.apply(.thinking(part: 2, of: 3))
        #expect(state.apply(.cancel) == .cancelRun)
        #expect(state.phase == .cancelled)
        #expect(state.statusLine == "2 suggestions, 0 accepted")
        #expect(state.droppedLine == "1 suggestion couldn't be placed")
        // Late events from the stopped run change nothing.
        _ = state.apply(.partStarted(2, of: 3))
        _ = state.apply(.placed([suggestion(3)], dropped: 0))
        _ = state.apply(.finished)
        #expect(state.phase == .cancelled)
        #expect(state.items.map(\.suggestion) == [suggestion(1), suggestion(2)])
        // Nothing is running any more.
        #expect(state.apply(.cancel) == .none)
        // The suggestions can still be reviewed.
        #expect(state.apply(.accept) == .applyEdits([suggestion(1)]))
    }

    @Test func failureKeepsSuggestionsAndShowsTheMessage() {
        var state = running()
        _ = state.apply(.placed([suggestion(1)], dropped: 0))
        let message = ModelError.cantReach(hostAndPort: "jethro:11434").message
        #expect(state.apply(.failed(message)) == .none)
        #expect(state.phase == .failed(message))
        #expect(state.statusLine == message)
        #expect(state.items.map(\.suggestion) == [suggestion(1)])
        #expect(state.apply(.cancel) == .none)
        #expect(state.apply(.accept) == .applyEdits([suggestion(1)]))
    }
}
