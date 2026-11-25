import Foundation

/// The text proofreading works on: a whole nvim buffer as it is now, unsaved
/// changes included, and the visual selection if there was one.
public struct ProofreadSource: Equatable, Sendable {
    /// nvim's buffer number.
    public let buffer: Int
    /// The buffer's name (its file), or "" for an unnamed buffer.
    public let path: String
    /// The whole buffer, lines joined with "\n" (no final line break).
    public let text: String
    /// UTF-16 offsets into `text` of the visual selection: charwise, or whole
    /// lines (without the last line's break) for a linewise or block one.
    public let selection: Range<Int>?

    public init(buffer: Int, path: String, text: String, selection: Range<Int>?) {
        self.buffer = buffer
        self.path = path
        self.text = text
        self.selection = selection
    }
}

/// What proofreading needs from nvim: the buffer and selection to read, and a
/// way to put accepted suggestions into the buffer as undoable edits (never
/// written to disk). Text and numbers travel as Lua arguments, never spliced
/// into code.
extension NvimClient {
    /// The current buffer. `selection` is set only in Visual mode (`v`, `V`
    /// or Ctrl-V, a block counting as its whole lines); nvim stays in it.
    public func proofreadSource() throws -> ProofreadSource {
        guard case let .array(values) = try request("nvim_exec_lua", [.string(Self.sourceLua), .array([])]),
              values.count == 8,
              case let .int(buffer) = values[0], case let .string(path) = values[1],
              let lines = Self.strings(values[2]), case let .string(mode) = values[3]
        else { throw Failure.nvim("unexpected reply reading the buffer") }
        let grid = LineGrid(lines)
        var selection: Range<Int>?
        if case let .int(l1) = values[4], case let .int(c1) = values[5],
           case let .int(l2) = values[6], case let .int(c2) = values[7]
        {
            // getpos(): 1-based lines and byte columns.
            var a = (row: Int(l1) - 1, byte: Int(c1) - 1), b = (row: Int(l2) - 1, byte: Int(c2) - 1)
            if (b.row, b.byte) < (a.row, a.byte) { swap(&a, &b) }
            if mode == "v" {
                selection = grid.offset(row: a.row, byte: a.byte)..<grid.offset(afterCharacterAt: b.row, byte: b.byte)
            } else {
                selection = grid.offset(row: a.row, byte: 0)..<grid.offset(row: b.row, byte: .max)
            }
        }
        return ProofreadSource(buffer: Int(buffer), path: path, text: grid.text, selection: selection)
    }

    /// Reads `buffer` again, finds each suggestion's text in it
    /// (`SuggestionPlacement.relocate`) and replaces the ones it finds, all
    /// as one undo step of their own. A suggestion that isn't found, or that
    /// overlaps one earlier in the document, is out of date. If the buffer
    /// isn't in the current window it is put there first; the user's other
    /// windows stay as they are. A wiped or unloaded buffer: all out of
    /// date, nothing changes. Both lists keep the order given.
    public func applySuggestions(_ suggestions: [Suggestion], buffer: Int) throws
        -> (applied: [Int], outOfDate: [Int])
    {
        // The buffer may change between reading it and editing it (the user
        // typing): the edit checks it didn't, and otherwise starts over.
        for _ in 0..<5 {
            guard let (lines, tick) = try bufferLines(buffer) else { break }
            let grid = LineGrid(lines)
            let located = suggestions.compactMap { s in
                SuggestionPlacement.relocate(s, in: grid.text).map { (id: s.id, range: $0, replacement: s.replacement) }
            }
            var kept: [(id: Int, range: Range<Int>, replacement: String)] = []
            for s in located.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
                if let last = kept.last, last.range.overlaps(s.range) { continue }
                kept.append(s)
            }
            let keptIDs = Set(kept.map(\.id))
            let result = (
                applied: suggestions.map(\.id).filter { keptIDs.contains($0) },
                outOfDate: suggestions.map(\.id).filter { !keptIDs.contains($0) })
            guard !kept.isEmpty else { return result }

            let edits: [MessagePackValue] = kept.reversed().map { s in
                let start = grid.position(of: s.range.lowerBound), end = grid.position(of: s.range.upperBound)
                return .array([
                    .int(Int64(start.row)), .int(Int64(start.byte)), .int(Int64(end.row)), .int(Int64(end.byte)),
                    .array(s.replacement.split(separator: "\n", omittingEmptySubsequences: false).map { .string(String($0)) }),
                ])
            }
            if try request("nvim_exec_lua", [
                .string(Self.applyLua), .array([.int(Int64(buffer)), .int(tick), .array(edits)]),
            ]) == .bool(true) {
                return result
            }
        }
        return ([], suggestions.map(\.id))
    }

    /// Finds the suggestion's text in `buffer` again, brings the buffer up in
    /// the current window if it isn't there, puts the cursor at the start of
    /// the text and centers it (`zz`). Does nothing if the text isn't found
    /// or the buffer is gone.
    public func showSuggestion(_ s: Suggestion, buffer: Int) throws {
        guard let (lines, _) = try bufferLines(buffer) else { return }
        let grid = LineGrid(lines)
        guard let range = SuggestionPlacement.relocate(s, in: grid.text) else { return }
        let start = grid.position(of: range.lowerBound)
        _ = try request("nvim_exec_lua", [
            .string(Self.showLua), .array([.int(Int64(buffer)), .int(Int64(start.row + 1)), .int(Int64(start.byte))]),
        ])
    }

    /// The buffer's lines and `b:changedtick`, or nil when it's wiped or
    /// unloaded.
    private func bufferLines(_ buffer: Int) throws -> (lines: [String], tick: Int64)? {
        guard case let .array(values) = try request("nvim_exec_lua", [
            .string(Self.linesLua), .array([.int(Int64(buffer))]),
        ]), values.count == 2, let lines = Self.strings(values[0]), case let .int(tick) = values[1]
        else { return nil }
        return (lines, tick)
    }

    private static func strings(_ value: MessagePackValue) -> [String]? {
        guard case let .array(items) = value else { return nil }
        return items.compactMap { item in
            guard case let .string(text) = item else { return nil }
            return text
        }
    }

    private static let sourceLua = """
        local buf = vim.api.nvim_get_current_buf()
        local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        local mode = vim.api.nvim_get_mode().mode
        if mode == "v" or mode == "V" or mode == "\\22" then
          local v, dot = vim.fn.getpos("v"), vim.fn.getpos(".")
          return { buf, vim.api.nvim_buf_get_name(buf), lines, mode, v[2], v[3], dot[2], dot[3] }
        end
        return { buf, vim.api.nvim_buf_get_name(buf), lines, mode, vim.NIL, vim.NIL, vim.NIL, vim.NIL }
        """

    private static let linesLua = """
        local buf = ...
        if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then return vim.NIL end
        return { vim.api.nvim_buf_get_lines(buf, 0, -1, false), vim.api.nvim_buf_get_changedtick(buf) }
        """

    /// Edits come last to first, so each one's positions are still those of
    /// the text they were computed from. Setting 'undolevels' (even to its own
    /// value) closes the undo block, so these edits are one step of their own,
    /// apart from typing before or after them in Insert mode.
    private static let applyLua = """
        local buf, tick, edits = ...
        if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf)
            or vim.api.nvim_buf_get_changedtick(buf) ~= tick then
          return false
        end
        if vim.api.nvim_win_get_buf(0) ~= buf then vim.api.nvim_win_set_buf(0, buf) end
        vim.go.undolevels = vim.go.undolevels
        for _, e in ipairs(edits) do
          vim.api.nvim_buf_set_text(buf, e[1], e[2], e[3], e[4], e[5])
        end
        vim.go.undolevels = vim.go.undolevels
        return true
        """

    private static let showLua = """
        local buf, row, col = ...
        if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then return end
        if vim.api.nvim_win_get_buf(0) ~= buf then vim.api.nvim_win_set_buf(0, buf) end
        vim.api.nvim_win_set_cursor(0, { row, col })
        vim.cmd("normal! zz")
        """
}

/// A buffer's lines joined with "\n", converting between UTF-16 offsets into
/// that text and nvim's (0-based row, byte column) positions.
private struct LineGrid {
    let lines: [String]
    let text: String
    /// UTF-16 offset in `text` where each line starts.
    private let starts: [Int]

    init(_ lines: [String]) {
        self.lines = lines.isEmpty ? [""] : lines
        text = self.lines.joined(separator: "\n")
        var starts: [Int] = []
        var offset = 0
        for line in self.lines {
            starts.append(offset)
            offset += line.utf16.count + 1
        }
        self.starts = starts
    }

    /// The row and byte column of a UTF-16 offset, which falls on a Character
    /// boundary (placement guarantees it).
    func position(of offset: Int) -> (row: Int, byte: Int) {
        var row = 0
        while row + 1 < starts.count, starts[row + 1] <= offset { row += 1 }
        let line = lines[row]
        let units = min(max(offset - starts[row], 0), line.utf16.count)
        let index = String.Index(utf16Offset: units, in: line)
        return (row, line.utf8.distance(from: line.startIndex, to: index))
    }

    /// The UTF-16 offset of the Character containing byte `byte` of `row`'s
    /// line (clamped to the line).
    func offset(row: Int, byte: Int) -> Int {
        let (row, line) = clampedLine(row)
        return starts[row] + characterSpan(in: line, containing: byte).lowerBound
    }

    /// The UTF-16 offset just past the Character containing byte `byte` of
    /// `row`'s line: the end of an inclusive selection, even when its last
    /// character takes several bytes. A byte past the line's end gives the end.
    func offset(afterCharacterAt row: Int, byte: Int) -> Int {
        let (row, line) = clampedLine(row)
        return starts[row] + characterSpan(in: line, containing: byte).upperBound
    }

    private func clampedLine(_ row: Int) -> (Int, String) {
        let row = min(max(row, 0), lines.count - 1)
        return (row, lines[row])
    }

    /// The UTF-16 span of the line's Character containing byte `byte`; past
    /// the line's end, the empty span at its end.
    private func characterSpan(in line: String, containing byte: Int) -> Range<Int> {
        var bytes = 0, units = 0
        for c in line {
            let next = bytes + c.utf8.count
            if byte < next { return units..<(units + c.utf16.count) }
            bytes = next
            units += c.utf16.count
        }
        return units..<units
    }
}
