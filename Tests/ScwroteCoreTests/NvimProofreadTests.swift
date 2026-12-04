import Foundation
import Testing
@testable import ScwroteCore

/// Proofreading reads the buffer and selection from nvim and puts accepted
/// edits back into the buffer as undoable changes. These run a real nvim on a
/// scratch (unnamed) buffer.
@Suite(.enabled(if: nvimPath != nil, "needs nvim on PATH"))
final class NvimProofreadTests {
    let nvim: HeadlessNvim
    let client: NvimClient

    init() throws {
        nvim = try HeadlessNvim()
        client = NvimClient(socketPath: nvim.socketPath)
    }

    @Test func readsTheBufferWithUnsavedChanges() throws {
        try setLines(["one two", "three"])

        let source = try client.proofreadSource()

        #expect(source.text == "one two\nthree")
        #expect(source.buffer == (try currentBuffer()))
        #expect(source.path == "")
        #expect(source.selection == nil)
    }

    @Test func readsTheBufferName() throws {
        let path = NSTemporaryDirectory() + "scwrote proofread \(UUID().uuidString).md"
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Data("saved\n".utf8).write(to: URL(fileURLWithPath: path))
        try client.edit(path)
        _ = try lua("vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'unsaved' })")

        let source = try client.proofreadSource()

        #expect(source.text == "unsaved")
        #expect(realpath(source.path) == realpath(path))
    }

    @Test func readsACharwiseSelection() throws {
        try setLines(["café — “quoted” 🙂 teh end", "next"])
        // Cursor on "c", select through the emoji: a multibyte last character.
        _ = try lua("vim.api.nvim_win_set_cursor(0, { 1, 0 })")
        try input("v")
        _ = try lua("vim.api.nvim_win_set_cursor(0, { 1, \(byteColumn(of: "🙂", in: "café — “quoted” 🙂 teh end")) })")

        let source = try client.proofreadSource()

        let text = "café — “quoted” 🙂 teh end\nnext"
        #expect(source.selection == 0..<utf16Offset(of: "🙂", in: text) + 2)
    }

    @Test func readsACharwiseSelectionMadeBackwards() throws {
        try setLines(["one two three", "four five"])
        _ = try lua("vim.api.nvim_win_set_cursor(0, { 2, 3 })")
        try input("v")
        _ = try lua("vim.api.nvim_win_set_cursor(0, { 1, 4 })")

        let source = try client.proofreadSource()

        // From "two" on line 1 through "r" (column 3) of "four", inclusive.
        #expect(source.selection == 4..<18)
    }

    @Test func readsALinewiseSelection() throws {
        try setLines(["first", "second line", "third", "fourth"])
        _ = try lua("vim.api.nvim_win_set_cursor(0, { 2, 3 })")
        try input("Vj")

        let source = try client.proofreadSource()

        #expect(try mode() == "V")
        // "second line\nthird", without the final line break.
        #expect(source.selection == 6..<23)
    }

    @Test func readsABlockSelectionAsLines() throws {
        try setLines(["first", "second line", "third", "fourth"])
        _ = try lua("vim.api.nvim_win_set_cursor(0, { 3, 2 })")
        try input("\u{16}k")

        let source = try client.proofreadSource()

        #expect(source.selection == 6..<23)
    }

    @Test func normalModeHasNoSelection() throws {
        try setLines(["first", "second"])
        try input("vj")
        try input("<Esc>")

        #expect(try client.proofreadSource().selection == nil)
    }

    @Test func acceptingIsOneUndoStep() throws {
        try setLines(["This is teh text.", "And more."])
        let buffer = try currentBuffer()
        let s = suggestion(1, "teh", "the", in: "This is teh text.\nAnd more.")

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [1])
        #expect(result.outOfDate == [])
        #expect(try text() == "This is the text.\nAnd more.")
        try undo()
        #expect(try text() == "This is teh text.\nAnd more.")
    }

    @Test func acceptAllIsOneUndoStep() throws {
        let original = "Teh first.\nA secnod line\nand a thrid one."
        try setLines(original.components(separatedBy: "\n"))
        let buffer = try currentBuffer()
        let suggestions = [
            suggestion(1, "Teh", "The", in: original),
            suggestion(2, "secnod", "second", in: original),
            suggestion(3, "thrid", "third", in: original),
        ]

        let result = try client.applySuggestions(suggestions, buffer: buffer)

        #expect(result.applied == [1, 2, 3])
        #expect(try text() == "The first.\nA second line\nand a third one.")
        try undo()
        #expect(try text() == original)
    }

    @Test func consecutiveAcceptsAreSeparateUndoSteps() throws {
        let original = "Teh first, teh second."
        try setLines([original])
        let buffer = try currentBuffer()
        let first = Suggestion(id: 1, range: 0..<3, original: "Teh", replacement: "The", reason: "")
        let second = Suggestion(id: 2, range: 11..<14, original: "teh", replacement: "the", reason: "")

        _ = try client.applySuggestions([first], buffer: buffer)
        _ = try client.applySuggestions([second], buffer: buffer)

        try undo()
        #expect(try text() == "The first, teh second.")
    }

    @Test func acceptingInInsertModeIsAStepOfItsOwn() throws {
        try setLines(["This is teh text."])
        let buffer = try currentBuffer()
        _ = try lua("vim.api.nvim_win_set_cursor(0, { 1, 0 })")
        try input("iHi, ")

        _ = try client.applySuggestions([suggestion(1, "teh", "the", in: "This is teh text.")], buffer: buffer)
        try input("so <Esc>")

        #expect(try text() == "Hi, so This is the text.")
        try undo()
        #expect(try text() == "Hi, This is the text.")
        try undo()
        #expect(try text() == "Hi, This is teh text.")
        try undo()
        #expect(try text() == "This is teh text.")
    }

    @Test func keepsOtherUnsavedChanges() throws {
        let original = "Teh first.\nUntouched."
        try setLines(original.components(separatedBy: "\n"))
        let buffer = try currentBuffer()
        let s = suggestion(1, "Teh", "The", in: original)
        _ = try lua("vim.api.nvim_buf_set_lines(0, 1, 2, false, { 'Changed by hand.' })")

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try text() == "The first.\nChanged by hand.")
        #expect(try lua("return vim.bo.modified") == .bool(true))
    }

    @Test func acceptsOnALineWithNonASCIIText() throws {
        let line = "café — “quoted” 🙂 teh end"
        try setLines(["intro", line, "outro"])
        let buffer = try currentBuffer()
        let s = suggestion(1, "teh", "the", in: "intro\n" + line + "\noutro")

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try text() == "intro\ncafé — “quoted” 🙂 the end\noutro")
    }

    @Test func acceptsAfterLinesInsertedAbove() throws {
        let original = "Some text.\nThis has teh typo."
        try setLines(original.components(separatedBy: "\n"))
        let buffer = try currentBuffer()
        let s = suggestion(1, "teh", "the", in: original)
        _ = try lua("vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'New line one.', 'New line two.' })")

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try text() == "New line one.\nNew line two.\nSome text.\nThis has the typo.")
    }

    @Test func aSuggestionWhoseTextIsGoneIsOutOfDate() throws {
        let original = "Teh first.\nA secnod line."
        try setLines(original.components(separatedBy: "\n"))
        let buffer = try currentBuffer()
        let suggestions = [suggestion(1, "Teh", "The", in: original), suggestion(2, "secnod", "second", in: original)]
        _ = try lua("vim.api.nvim_buf_set_lines(0, 1, 2, false, { 'A rewritten line.' })")

        let result = try client.applySuggestions(suggestions, buffer: buffer)

        #expect(result.applied == [1])
        #expect(result.outOfDate == [2])
        #expect(try text() == "The first.\nA rewritten line.")
    }

    @Test func overlappingSuggestionsKeepTheFirst() throws {
        let original = "a big cat sat"
        try setLines([original])
        let buffer = try currentBuffer()
        let first = Suggestion(id: 1, range: 2..<9, original: "big cat", replacement: "large cat", reason: "")
        let second = Suggestion(id: 2, range: 6..<13, original: "cat sat", replacement: "cat sits", reason: "")

        let result = try client.applySuggestions([second, first], buffer: buffer)

        #expect(result.applied == [1])
        #expect(result.outOfDate == [2])
        #expect(try text() == "a large cat sat")
    }

    @Test func aReplacementCanBreakLines() throws {
        let original = "One long line here.\nEnd."
        try setLines(original.components(separatedBy: "\n"))
        let buffer = try currentBuffer()
        let s = Suggestion(id: 1, range: 0..<19, original: "One long line here.", replacement: "One line.\nAnother line.", reason: "")

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try text() == "One line.\nAnother line.\nEnd.")
    }

    @Test func aSpanCanCrossLines() throws {
        let original = "the end of\na line"
        try setLines(original.components(separatedBy: "\n"))
        let buffer = try currentBuffer()
        let s = Suggestion(id: 1, range: 4..<12, original: "end of\na", replacement: "end of\nthe", reason: "")

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try text() == "the end of\nthe line")
    }

    @Test func acceptOnAWipedBufferReportsOutOfDate() throws {
        let original = "This is teh text."
        try setLines([original])
        let buffer = try currentBuffer()
        _ = try lua("vim.cmd('enew')")
        _ = try lua("vim.cmd('bwipeout! \(buffer)')")
        let s = suggestion(1, "teh", "the", in: original)

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [])
        #expect(result.outOfDate == [1])
        #expect(try text() == "")
    }

    @Test func acceptOnAnUnloadedBufferReportsOutOfDate() throws {
        let path = NSTemporaryDirectory() + "scwrote proofread \(UUID().uuidString).md"
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Data("This is teh text.\n".utf8).write(to: URL(fileURLWithPath: path))
        try client.edit(path)
        let buffer = try currentBuffer()
        _ = try lua("vim.cmd('enew')")
        _ = try lua("vim.cmd('bdelete \(buffer)')")
        let s = suggestion(1, "teh", "the", in: "This is teh text.")

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [])
        #expect(result.outOfDate == [1])
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "This is teh text.\n")
    }

    @Test func bringsAHiddenBufferUp() throws {
        let original = "This is teh text."
        try setLines([original])
        let buffer = try currentBuffer()
        _ = try lua("vim.cmd('enew')")
        _ = try lua("vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'other teh' })")
        let other = try currentBuffer()
        #expect(other != buffer)
        let s = suggestion(1, "teh", "the", in: original)

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try currentBuffer() == buffer)
        #expect(try text() == "This is the text.")
        #expect(try lua("return vim.api.nvim_buf_get_lines(\(other), 0, -1, false)") == .array([.string("other teh")]))
    }

    @Test func focusesAWindowAlreadyShowingTheBuffer() throws {
        try setLines(["This is teh text."])
        let buffer = try currentBuffer()
        let shown = try lua("return vim.api.nvim_get_current_win()")
        _ = try lua("vim.cmd('vnew')")
        guard case let .int(other) = try lua("return vim.api.nvim_get_current_win()") else {
            Issue.record("no window"); return
        }
        let otherBuffer = try currentBuffer()

        let result = try client.applySuggestions([suggestion(1, "teh", "the", in: "This is teh text.")], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try lua("return #vim.api.nvim_list_wins()") == .int(2))
        #expect(try lua("return vim.api.nvim_get_current_win()") == shown)
        #expect(try currentBuffer() == buffer)
        #expect(try lua("return vim.api.nvim_win_get_buf(\(other))") == .int(Int64(otherBuffer)))
        #expect(try text() == "This is the text.")
    }

    @Test func acceptsInASplitWithNohiddenAndAModifiedCurrentBuffer() throws {
        try setLines(["This is teh text."])
        let buffer = try currentBuffer()
        _ = try lua("vim.o.hidden = false")
        _ = try lua("vim.cmd('new')")
        _ = try lua("vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'unsaved here' })")
        let modified = try currentBuffer()

        let result = try client.applySuggestions([suggestion(1, "teh", "the", in: "This is teh text.")], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try currentBuffer() == buffer)
        #expect(try text() == "This is the text.")
        #expect(try lua("return vim.api.nvim_buf_get_lines(\(modified), 0, -1, false)") == .array([.string("unsaved here")]))
        #expect(try lua("return #vim.fn.win_findbuf(\(buffer))") == .int(1))
    }

    @Test func showSuggestionFocusesAWindowAlreadyShowingTheBuffer() throws {
        try setLines(["one", "This is teh text."])
        let buffer = try currentBuffer()
        let shown = try lua("return vim.api.nvim_get_current_win()")
        _ = try lua("vim.cmd('vnew')")

        try client.showSuggestion(suggestion(1, "teh", "the", in: "one\nThis is teh text."), buffer: buffer)

        #expect(try lua("return #vim.api.nvim_list_wins()") == .int(2))
        #expect(try lua("return vim.api.nvim_get_current_win()") == shown)
        #expect(try lua("return vim.api.nvim_win_get_cursor(0)") == .array([.int(2), .int(8)]))
    }

    @Test func aReplacementBreaksALineEndingInCarriageReturn() throws {
        // A 'fileformat=unix' buffer whose first line ends in "\r" (mixed line ends).
        let original = "One long line here.\r\nEnd."
        try setLines(["One long line here.\r", "End."])
        let buffer = try currentBuffer()
        let s = Suggestion(
            id: 1, range: 9..<25, original: "line here.\r\nEnd.", replacement: "line.\r\nThe end.", reason: "")
        let earlier = suggestion(2, "One", "Just one", in: original)

        let result = try client.applySuggestions([earlier, s], buffer: buffer)

        #expect(result.applied == [2, 1])
        #expect(try lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)")
            == .array([.string("Just one long line.\r"), .string("The end.")]))
    }

    @Test func aDosBufferTakesNoCarriageReturnFromAReplacement() throws {
        // nvim hides a 'fileformat=dos' line end: its lines hold no "\r".
        try setLines(["One long line here.", "End."])
        _ = try lua("vim.bo.fileformat = 'dos'")
        let buffer = try currentBuffer()
        let s = suggestion(1, "line here.", "line.\r\nAnd here.", in: "One long line here.\nEnd.")

        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try lua("return vim.api.nvim_buf_get_lines(0, 0, -1, false)")
            == .array([.string("One long line."), .string("And here."), .string("End.")]))
    }

    @Test func anAutocmdEditingTheBufferWhileItIsBroughtUpDoesNotMisplaceEdits() throws {
        let original = "This is teh text."
        try setLines([original])
        let buffer = try currentBuffer()
        _ = try lua("vim.cmd('enew')")
        _ = try client.request("nvim_exec_lua", [
            .string("""
                local buf = ...
                vim.api.nvim_create_autocmd("BufEnter", { buffer = buf, once = true, callback = function()
                  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "inserted" })
                end })
                """),
            .array([.int(Int64(buffer))]),
        ])

        let result = try client.applySuggestions([suggestion(1, "teh", "the", in: original)], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try currentBuffer() == buffer)
        #expect(try text() == "inserted\nThis is the text.")
    }

    @Test func anOptionSetAutocmdEditingTheBufferDoesNotMisplaceEdits() throws {
        let original = "This is teh text."
        try setLines([original])
        let buffer = try currentBuffer()
        _ = try client.request("nvim_exec_lua", [
            .string("""
                local buf = ...
                vim.api.nvim_create_autocmd("OptionSet", { pattern = "undolevels", once = true, callback = function()
                  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "inserted" })
                end })
                """),
            .array([.int(Int64(buffer))]),
        ])

        let result = try client.applySuggestions([suggestion(1, "teh", "the", in: original)], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try text() == "inserted\nThis is the text.")
    }

    @Test func aLineWithAnInvalidByteIsOutOfDate() throws {
        // Byte 0xFF isn't UTF-8: the line decodes with U+FFFD, three bytes where nvim has one.
        _ = try lua("vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'bad \\255 teh end', 'good tset end' })")
        let buffer = try currentBuffer()
        let source = try client.proofreadSource()
        let bad = suggestion(1, "teh", "the", in: source.text)
        let good = suggestion(2, "tset", "test", in: source.text)
        #expect(source.text == "bad \u{FFFD} teh end\ngood tset end")

        let result = try client.applySuggestions([bad, good], buffer: buffer)

        #expect(result.applied == [2])
        #expect(result.outOfDate == [1])
        #expect(try lua("return vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'bad \\255 teh end'") == .bool(true))
        #expect(try lua("return vim.api.nvim_buf_get_lines(0, 1, 2, false)[1]") == .string("good test end"))
    }

    @Test func editsGoInLastToFirstSoByteShiftsDoNotMoveLaterOnes() throws {
        // "café" → "cafe" keeps UTF-16 length but drops a byte: later edits
        // placed from the old byte columns would land one byte off.
        let original = "café teh 🙂 sentance end"
        try setLines([original])
        let buffer = try currentBuffer()
        let suggestions = [
            suggestion(1, "café", "cafe", in: original),
            suggestion(2, "teh", "the", in: original),
            suggestion(3, "sentance", "a sentence", in: original),
        ]

        let result = try client.applySuggestions(suggestions, buffer: buffer)

        #expect(result.applied == [1, 2, 3])
        #expect(try text() == "cafe the 🙂 a sentence end")
    }

    /// The same words in a fenced code block nearby (never proofread) don't
    /// stop the suggestion from applying, or the cursor from going to it.
    @Test func acceptsAQuoteThatAlsoSitsInANearbyCodeBlock() throws {
        let lines = ["I saw teh cat.", "", "```", "teh cat", "```"]
        try setLines(lines)
        let buffer = try currentBuffer()
        let s = Suggestion(id: 1, range: 6..<13, original: "teh cat", replacement: "the cat", reason: "")

        try client.showSuggestion(s, buffer: buffer)
        #expect(try lua("return vim.api.nvim_win_get_cursor(0)") == .array([.int(1), .int(6)]))
        let result = try client.applySuggestions([s], buffer: buffer)

        #expect(result.applied == [1])
        #expect(try text() == "I saw the cat.\n\n```\nteh cat\n```")
    }

    /// The heading's quote ("teh") also sits in a fenced code block nearby,
    /// which was never sent to the model. Once the user fixes the heading by
    /// hand, accepting doesn't go looking and edit the code block: the
    /// suggestion is out of date.
    @Test func aQuoteAlsoInACodeBlockIsNotSearchedForOnceItsSpanChanged() throws {
        let source = "# Notes on teh editor\n\nSome prose here.\n\n```\nteh quick brown fox\n```"
        let parts = ProofreadParts.cut(source, isMarkdown: true, budget: 3000)
        let placed = SuggestionPlacement.place(
            [ProposedEdit(original: "teh", replacement: "the", reason: "")], in: parts[0], source: source, firstID: 1)
        let s = try #require(placed.kept.first)
        let edited = source.replacingOccurrences(of: "Notes on teh", with: "Notes on the")
        try setLines(edited.components(separatedBy: "\n"))

        let result = try client.applySuggestions([s], buffer: try currentBuffer())

        #expect(result.applied.isEmpty)
        #expect(result.outOfDate == [1])
        #expect(try text() == edited)
    }

    /// After an accept that changes the length of the text, a later
    /// suggestion still applies where it was meant, though its quote ("its")
    /// occurs three times nearby: the panel's state moved its span.
    @Test func acceptsALaterSuggestionAfterALengthChangingAccept() throws {
        let original = "Teh sentance has its typo.\nThen its here and its there."
        try setLines(original.components(separatedBy: "\n"))
        let buffer = try currentBuffer()
        let second = utf16Offset(of: "its here", in: original)
        var state = ProofreadState(fileName: "", destination: "", phase: .thinking(part: 1, of: 1))
        _ = state.apply(.placed([
            suggestion(1, "sentance", "sentence that", in: original),
            Suggestion(id: 2, range: second..<second + 3, original: "its", replacement: "it's", reason: ""),
        ], dropped: 0))

        let first = try client.applySuggestions([state.items[0].suggestion], buffer: buffer)
        #expect(first.applied == [1])
        _ = state.apply(.accepted(ids: first.applied))
        let later = try client.applySuggestions([state.items[1].suggestion], buffer: buffer)

        #expect(later.applied == [2])
        #expect(try text() == "Teh sentence that has its typo.\nThen it's here and its there.")
    }

    @Test func showSuggestionMovesTheCursor() throws {
        var lines = (1...100).map { "line \($0)" }
        lines[59] = "café 🙂 has teh typo"
        try setLines(lines)
        let buffer = try currentBuffer()
        let text = lines.joined(separator: "\n")
        let s = suggestion(1, "teh", "the", in: text)
        _ = try lua("vim.cmd('enew')")

        try client.showSuggestion(s, buffer: buffer)

        #expect(try currentBuffer() == buffer)
        let column = byteColumn(of: "teh", in: lines[59])
        #expect(try lua("return vim.api.nvim_win_get_cursor(0)") == .array([.int(60), .int(Int64(column))]))
        let winline = try lua("return vim.fn.winline()")
        let height = try lua("return vim.api.nvim_win_get_height(0)")
        guard case let .int(row) = winline, case let .int(rows) = height else { Issue.record("no window size"); return }
        #expect(row == (rows + 1) / 2)
    }

    @Test func showSuggestionThatDoesNotRelocateDoesNothing() throws {
        try setLines(["nothing here", "at all"])
        let buffer = try currentBuffer()
        _ = try lua("vim.api.nvim_win_set_cursor(0, { 2, 1 })")
        let s = Suggestion(id: 1, range: 0..<3, original: "teh", replacement: "the", reason: "")

        try client.showSuggestion(s, buffer: buffer)

        #expect(try lua("return vim.api.nvim_win_get_cursor(0)") == .array([.int(2), .int(1)]))
    }

    // MARK: - Helpers

    private func lua(_ code: String) throws -> MessagePackValue {
        try client.request("nvim_exec_lua", [.string(code), .array([])])
    }

    private func setLines(_ lines: [String]) throws {
        _ = try client.request("nvim_exec_lua", [
            .string("vim.api.nvim_buf_set_lines(0, 0, -1, false, ...)"),
            .array([.array(lines.map { .string($0) })]),
        ])
    }

    private func input(_ keys: String) throws {
        _ = try client.request("nvim_input", [.string(keys)])
    }

    private func mode() throws -> String? {
        guard case let .map(map) = try client.request("nvim_get_mode", []),
              case let .string(mode) = map[.string("mode")] else { return nil }
        return mode
    }

    private func currentBuffer() throws -> Int {
        guard case let .int(buffer) = try lua("return vim.api.nvim_get_current_buf()") else { return -1 }
        return Int(buffer)
    }

    private func text() throws -> String {
        guard case let .string(text) = try lua("return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\\n')")
        else { return "" }
        return text
    }

    private func undo() throws {
        _ = try lua("vim.cmd('undo')")
    }

    private func suggestion(_ id: Int, _ original: String, _ replacement: String, in text: String) -> Suggestion {
        let start = utf16Offset(of: original, in: text)
        return Suggestion(
            id: id, range: start..<start + original.utf16.count, original: original,
            replacement: replacement, reason: "")
    }

    private func utf16Offset(of needle: String, in text: String) -> Int {
        guard let range = text.range(of: needle) else { return -1 }
        return text.utf16.distance(from: text.startIndex, to: range.lowerBound)
    }

    private func byteColumn(of needle: String, in line: String) -> Int {
        guard let range = line.range(of: needle) else { return -1 }
        return line.utf8.distance(from: line.startIndex, to: range.lowerBound)
    }
}
