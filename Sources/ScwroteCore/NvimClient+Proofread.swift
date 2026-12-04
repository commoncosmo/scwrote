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
    /// overlaps one earlier in the document, or that touches a line that
    /// isn't valid UTF-8 (its byte columns can't be known), is out of date.
    /// The buffer is brought up first: a window already showing it gets the
    /// focus, otherwise the current window switches to it. A wiped or
    /// unloaded buffer: all out of date, nothing changes. Both lists keep the
    /// order given.
    public func applySuggestions(_ suggestions: [Suggestion], buffer: Int) throws
        -> (applied: [Int], outOfDate: [Int])
    {
        // The buffer may change between reading it and editing it (the user
        // typing, or an autocmd run by bringing the buffer up): the edit
        // checks it didn't, and otherwise starts over.
        for _ in 0..<5 {
            guard let grid = try bufferGrid(buffer) else { break }
            let located = suggestions.compactMap { s in
                SuggestionPlacement.relocate(s, in: grid.text)
                    .flatMap { grid.isSafe($0) ? (id: s.id, range: $0, replacement: s.replacement) : nil }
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
                    // Split on scalars: "\r\n" is one Character, but nvim's lines
                    // break at every "\n".
                    .array(s.replacement.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
                        .map { .string(String($0)) }),
                ])
            }
            if try request("nvim_exec_lua", [
                .string(Self.applyLua), .array([.int(Int64(buffer)), .int(grid.tick), .array(edits)]),
            ]) == .bool(true) {
                return result
            }
        }
        return ([], suggestions.map(\.id))
    }

    /// Finds the suggestion's text in `buffer` again, brings the buffer up
    /// (as `applySuggestions` does), puts the cursor at the start of the text
    /// and centers it (`zz`); on a line that isn't valid UTF-8, at the line's
    /// start. Does nothing if the text isn't found or the buffer is gone.
    public func showSuggestion(_ s: Suggestion, buffer: Int) throws {
        guard let grid = try bufferGrid(buffer),
              let range = SuggestionPlacement.relocate(s, in: grid.text) else { return }
        var start = grid.position(of: range.lowerBound)
        if !grid.isSafe(range.lowerBound..<range.lowerBound) { start.byte = 0 }
        _ = try request("nvim_exec_lua", [
            .string(Self.showLua), .array([.int(Int64(buffer)), .int(Int64(start.row + 1)), .int(Int64(start.byte))]),
        ])
    }

    /// The buffer's lines and `b:changedtick`, or nil when it's wiped or
    /// unloaded. Strings arrive decoded with U+FFFD for bytes that aren't
    /// UTF-8, which moves byte columns: nvim also reports, for each line with
    /// non-ASCII bytes, its byte length and how many real U+FFFD it holds, and
    /// a line where either differs from what was decoded is unsafe.
    private func bufferGrid(_ buffer: Int) throws -> LineGrid? {
        guard case let .array(values) = try request("nvim_exec_lua", [
            .string(Self.linesLua), .array([.int(Int64(buffer))]),
        ]), values.count == 3, let lines = Self.strings(values[0]), case let .int(tick) = values[1],
            case let .array(checks) = values[2]
        else { return nil }
        var unsafe = Set<Int>()
        for check in checks {
            guard case let .array(c) = check, c.count == 3, case let .int(row) = c[0],
                  case let .int(bytes) = c[1], case let .int(replacements) = c[2],
                  lines.indices.contains(Int(row))
            else { continue }
            let line = lines[Int(row)]
            if line.utf8.count != bytes || line.unicodeScalars.count(where: { $0 == "\u{FFFD}" }) != replacements {
                unsafe.insert(Int(row))
            }
        }
        return LineGrid(lines, tick: tick, unsafeRows: unsafe)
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
        local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        local checks = {}
        for i, line in ipairs(lines) do
          if line:find("[\\128-\\255]") then
            local _, replacements = line:gsub("\\239\\191\\189", "")
            table.insert(checks, { i - 1, #line, replacements })
          end
        end
        return { lines, vim.api.nvim_buf_get_changedtick(buf), checks }
        """

    /// Edits come last to first, so each one's positions are still those of
    /// the text they were computed from. Returns false, having changed no
    /// text, when the buffer is gone, its text changed since it was read
    /// (checked again after bringing it up and after the first 'undolevels'
    /// set, since autocmds can edit it), or an edit doesn't fit it. Setting
    /// 'undolevels' (even to its own value) closes the undo block, so these
    /// edits are one step of their own, apart from typing before or after
    /// them in Insert mode. In a 'fileformat=dos' buffer the "\r" before a
    /// break in a replacement is part of the hidden line end, so it's dropped.
    private static let applyLua = """
        local buf, tick, edits = ...
        local function unchanged()
          return vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf)
            and vim.api.nvim_buf_get_changedtick(buf) == tick
        end
        if not unchanged() then return false end
        local count = vim.api.nvim_buf_line_count(buf)
        local dos = vim.bo[buf].fileformat == "dos"
        for _, e in ipairs(edits) do
          local sr, sc, er, ec, pieces = e[1], e[2], e[3], e[4], e[5]
          if sr < 0 or er >= count or sr > er then return false end
          local first = vim.api.nvim_buf_get_lines(buf, sr, sr + 1, true)[1]
          local last = vim.api.nvim_buf_get_lines(buf, er, er + 1, true)[1]
          if sc < 0 or sc > #first or ec < 0 or ec > #last or (sr == er and sc > ec) then return false end
          for i, piece in ipairs(pieces) do
            if dos and i < #pieces then piece = piece:gsub("\\r$", ""); pieces[i] = piece end
            if piece:find("\\n") then return false end
          end
        end
        """ + bringUpLua + """
        bring_up(buf)
        if not unchanged() then return false end
        vim.go.undolevels = vim.go.undolevels
        if not unchanged() then return false end
        for _, e in ipairs(edits) do
          vim.api.nvim_buf_set_text(buf, e[1], e[2], e[3], e[4], e[5])
        end
        vim.go.undolevels = vim.go.undolevels
        return true
        """

    private static let showLua = """
        local buf, row, col = ...
        if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then return end
        """ + bringUpLua + """
        bring_up(buf)
        pcall(vim.api.nvim_win_set_cursor, 0, { row, col })
        vim.cmd("normal! zz")
        """

    /// `bring_up(buf)`: nothing if the current window shows `buf`; else the
    /// focus goes to a window (in this tab) that shows it; else the current
    /// window switches to it. Focusing an existing window avoids two windows
    /// on one buffer, and E37 with 'nohidden' and a modified current buffer.
    private static let bringUpLua = """

        local function bring_up(buf)
          if vim.api.nvim_win_get_buf(0) == buf then return end
          local win = vim.fn.bufwinid(buf)
          if win ~= -1 then
            vim.api.nvim_set_current_win(win)
          else
            vim.api.nvim_win_set_buf(0, buf)
          end
        end

        """
}

/// A buffer's lines joined with "\n", converting between UTF-16 offsets into
/// that text and nvim's (0-based row, byte column) positions.
private struct LineGrid {
    let lines: [String]
    let text: String
    /// The buffer's `b:changedtick` when the lines were read.
    let tick: Int64
    /// Rows whose decoded text doesn't match nvim's bytes.
    private let unsafeRows: Set<Int>
    /// UTF-16 offset in `text` where each line starts.
    private let starts: [Int]

    init(_ lines: [String], tick: Int64 = 0, unsafeRows: Set<Int> = []) {
        self.tick = tick
        self.unsafeRows = unsafeRows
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

    /// Whether no row that `range` touches is unsafe.
    func isSafe(_ range: Range<Int>) -> Bool {
        unsafeRows.isEmpty
            || !(position(of: range.lowerBound).row...position(of: range.upperBound).row).contains(where: unsafeRows.contains)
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
