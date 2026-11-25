import Foundation

/// One piece of a file sent to the model on its own.
public struct ProofreadPart: Equatable, Sendable {
    /// An exact substring of the source (never trimmed inside, never joined across a held-back block).
    public let text: String
    /// UTF-16 offset of `text` in the source.
    public let startOffset: Int
    /// Inline code and URLs, as UTF-16 ranges within `text`. The model must not change these.
    public let protectedOffsets: [Range<Int>]

    public init(text: String, startOffset: Int, protectedOffsets: [Range<Int>]) {
        self.text = text
        self.startOffset = startOffset
        self.protectedOffsets = protectedOffsets
    }
}

/// Cuts a file's text into parts for proofreading. Parts break at blank lines;
/// a paragraph over the budget breaks at sentence ends; a sentence over the
/// budget is cut at the last whitespace before the budget, else at the budget.
/// In Markdown, fenced and indented code, front matter and HTML blocks are
/// never sent, and inline code and URLs are reported as protected.
/// Budget is in Characters; offsets are UTF-16 code units.
public enum ProofreadParts {
    public static func cut(_ text: String, isMarkdown: Bool, budget: Int) -> [ProofreadPart] {
        let budget = max(1, budget)
        let cs = Array(text)
        var utf16At = [Int]()
        utf16At.reserveCapacity(cs.count + 1)
        var running = 0
        for c in cs {
            utf16At.append(running)
            running += c.utf16.count
        }
        utf16At.append(running)

        let lines = splitLines(cs)
        let masked = isMarkdown ? maskedLines(cs, lines) : [Bool](repeating: false, count: lines.count)

        // Paragraphs: runs of non-blank, non-masked lines. `region` changes at
        // every masked line so parts never join across a held-back block.
        var paragraphs: [(a: Int, b: Int, region: Int)] = []
        var region = 0
        var open: (a: Int, b: Int)?
        func closeParagraph() {
            if let o = open { paragraphs.append((o.a, o.b, region)); open = nil }
        }
        for (i, line) in lines.enumerated() {
            if masked[i] {
                closeParagraph()
                region += 1
            } else if isBlank(cs, line) {
                closeParagraph()
            } else if let o = open {
                open = (o.a, line.end)
            } else {
                open = (line.start, line.end)
            }
        }
        closeParagraph()

        // Protected spans are found per paragraph before any cutting, so a cut
        // can avoid landing inside one. Backtick spans never cross a blank line.
        var spans: [Range<Int>] = []
        if isMarkdown {
            for p in paragraphs { spans.append(contentsOf: protectedSpans(cs, p.a, p.b)) }
        }

        var ranges: [(Int, Int)] = []
        func emit(_ a: Int, _ b: Int) {
            if b - a <= budget {
                ranges.append((a, b))
            } else {
                let inside = spans.filter { $0.upperBound > a && $0.lowerBound < b }
                ranges.append(contentsOf: splitBySentences(cs, a, b, budget, inside))
            }
        }
        var current: (a: Int, b: Int, region: Int)?
        for p in paragraphs {
            if let c = current, c.region == p.region, p.b - c.a <= budget {
                current = (c.a, p.b, c.region)
            } else {
                if let c = current { emit(c.a, c.b) }
                current = p
            }
        }
        if let c = current { emit(c.a, c.b) }

        return ranges.map { a, b in
            let protected: [Range<Int>] = spans.compactMap { span in
                let lo = max(span.lowerBound, a), hi = min(span.upperBound, b)
                return lo < hi ? (utf16At[lo] - utf16At[a])..<(utf16At[hi] - utf16At[a]) : nil
            }
            return ProofreadPart(text: String(cs[a..<b]), startOffset: utf16At[a], protectedOffsets: protected)
        }
    }

    // MARK: Lines

    private struct Line {
        let start: Int  // index into the Character array
        let end: Int    // exclusive, before the line terminator
    }

    private static func splitLines(_ cs: [Character]) -> [Line] {
        var lines: [Line] = []
        var start = 0
        for (i, c) in cs.enumerated() where c.isNewline {
            lines.append(Line(start: start, end: i))
            start = i + 1
        }
        if start < cs.count { lines.append(Line(start: start, end: cs.count)) }
        return lines
    }

    private static func isBlank(_ cs: [Character], _ line: Line) -> Bool {
        cs[line.start..<line.end].allSatisfy { $0.isWhitespace }
    }

    // MARK: Markdown blocks that are not sent

    /// Strips block-quote markers; returns the quote depth and what follows.
    private static func stripQuotes(_ s: String) -> (depth: Int, rest: Substring) {
        var rest = Substring(s)
        var depth = 0
        while true {
            let t = rest.drop(while: { $0 == " " })
            guard rest.count - t.count <= 3, t.first == ">" else { break }
            depth += 1
            rest = t.dropFirst()
            if rest.first == " " { rest = rest.dropFirst() }
        }
        return (depth, rest)
    }

    private static func indentWidth(_ s: Substring) -> Int {
        var n = 0
        for c in s {
            if c == " " { n += 1 } else if c == "\t" { n += 4 } else { break }
        }
        return n
    }

    /// If the text starts a list item, the column where its content begins and the content.
    private static func listMarker(_ s: Substring, indent: Int) -> (column: Int, content: Substring)? {
        let body = s.drop(while: { $0 == " " || $0 == "\t" })
        var len = 0
        if let f = body.first, "-+*".contains(f) {
            len = 1
        } else {
            let digits = body.prefix(while: { $0.isASCII && $0.isNumber }).count
            guard (1...9).contains(digits) else { return nil }
            let after = body.dropFirst(digits)
            guard let d = after.first, d == "." || d == ")" else { return nil }
            len = digits + 1
        }
        let after = body.dropFirst(len)
        if let f = after.first, f != " ", f != "\t" { return nil }
        let gap = after.prefix(while: { $0 == " " }).count
        let pad = after.isEmpty ? 1 : (gap >= 5 ? 1 : max(gap, 1))
        return (indent + len + pad, after.dropFirst(min(gap, pad)))
    }

    private static func maskedLines(_ cs: [Character], _ lines: [Line]) -> [Bool] {
        var masked = [Bool](repeating: false, count: lines.count)
        func content(_ i: Int) -> String { String(cs[lines[i].start..<lines[i].end]) }
        func trimmedTrailing(_ s: String) -> String {
            var s = Substring(s)
            while let l = s.last, l.isWhitespace { s = s.dropLast() }
            return String(s)
        }

        var i = 0
        if !lines.isEmpty, trimmedTrailing(content(0)) == "---" {
            var j = 1
            while j < lines.count {
                let t = trimmedTrailing(content(j))
                if t == "---" || t == "..." { break }
                j += 1
            }
            if j < lines.count {
                for k in 0...j { masked[k] = true }
                i = j + 1
            }
        }

        var prevBlankOrStart = true
        var prevIndentedCode = false
        var listColumns: [Int] = []  // content columns of the open list items
        var fence: (char: Character, length: Int, depth: Int, base: Int)?

        while i < lines.count {
            let raw = content(i)
            let (depth, rest) = stripQuotes(raw)

            if let f = fence {
                let blank = rest.allSatisfy { $0.isWhitespace }
                if blank || depth >= f.depth {
                    masked[i] = true
                    if !blank, indentWidth(rest) - f.base <= 3,
                       closesFence(rest.drop(while: { $0 == " " || $0 == "\t" }), (f.char, f.length)) {
                        fence = nil
                    }
                    i += 1
                    continue
                }
                fence = nil  // the quote ended: this line is outside the fence
            }

            if rest.allSatisfy({ $0.isWhitespace }) {
                prevBlankOrStart = true
                i += 1
                continue
            }

            let indent = indentWidth(rest)
            let marker = listMarker(rest, indent: indent)

            // Lines leaving the open list items close them.
            while let top = listColumns.last, indent < top, prevBlankOrStart || marker != nil {
                listColumns.removeLast()
            }

            // Indented code, only where no list item is open.
            if listColumns.isEmpty, indent >= 4, prevBlankOrStart || prevIndentedCode {
                masked[i] = true
                prevIndentedCode = true
                prevBlankOrStart = false
                i += 1
                continue
            }

            var body = rest.drop(while: { $0 == " " || $0 == "\t" })
            var base = listColumns.last ?? 0
            var relIndent = max(0, indent - base)
            if let m = marker {
                listColumns.append(m.column)
                base = m.column
                body = m.content.drop(while: { $0 == " " || $0 == "\t" })
                relIndent = 0
            }

            if relIndent <= 3, let f = openingFence(body) {
                masked[i] = true
                fence = (f.char, f.length, depth, base)
                prevBlankOrStart = false
                prevIndentedCode = false
                i += 1
                continue
            }
            if marker == nil, prevBlankOrStart, startsHTMLBlock(rest) {
                var j = i
                while j < lines.count, !isBlank(cs, lines[j]) {
                    masked[j] = true
                    j += 1
                }
                i = j
                prevBlankOrStart = false
                prevIndentedCode = false
                continue
            }
            prevBlankOrStart = false
            prevIndentedCode = false
            i += 1
        }
        return masked
    }

    private static func openingFence(_ body: Substring) -> (char: Character, length: Int)? {
        guard let first = body.first, first == "`" || first == "~" else { return nil }
        let run = body.prefix(while: { $0 == first }).count
        guard run >= 3 else { return nil }
        if first == "`", body.dropFirst(run).contains("`") { return nil }
        return (first, run)
    }

    private static func closesFence(_ body: Substring, _ fence: (char: Character, length: Int)) -> Bool {
        let run = body.prefix(while: { $0 == fence.char }).count
        guard run >= fence.length else { return false }
        return body.dropFirst(run).allSatisfy { $0.isWhitespace }
    }

    private static func startsHTMLBlock(_ s: Substring) -> Bool {
        let body = Array(s.drop(while: { $0 == " " }))
        guard s.count - body.count <= 3, body.first == "<" else { return false }
        if body.count >= 4, String(body[0..<4]) == "<!--" { return true }
        var k = 1
        if k < body.count, body[k] == "/" { k += 1 }
        guard k < body.count, body[k].isASCII, body[k].isLetter else { return false }
        while k < body.count, body[k].isASCII, body[k].isLetter || body[k].isNumber || body[k] == "-" { k += 1 }
        // `<https://…>` and `<me@host>` are autolinks, not HTML tags.
        return k == body.count || body[k] == " " || body[k] == "\t" || body[k] == ">" || body[k] == "/"
    }

    // MARK: Sentences

    private static func inside(_ e: Int, _ spans: [Range<Int>]) -> Range<Int>? {
        spans.first { $0.lowerBound < e && e < $0.upperBound }
    }

    /// Splits [a, b) (a paragraph over the budget) into pieces of at most `budget`,
    /// never cutting inside a protected span unless the span alone exceeds the budget.
    private static func splitBySentences(
        _ cs: [Character], _ a: Int, _ b: Int, _ budget: Int, _ spans: [Range<Int>]
    ) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var start = a
        while start < b {
            while start < b, cs[start].isWhitespace { start += 1 }
            if start >= b { break }
            let limit = start + budget
            var end: Int
            if b <= limit {
                end = b
            } else if let e = lastSentenceEnd(cs, start, limit, spans) {
                end = e
            } else if let w = lastWhitespace(cs, start, limit, spans) {
                end = w
            } else if let s = inside(limit, spans), s.lowerBound > start {
                end = s.lowerBound
            } else {
                end = limit
            }
            var trimmed = end
            while trimmed > start, cs[trimmed - 1].isWhitespace { trimmed -= 1 }
            if trimmed > start { out.append((start, trimmed)) }
            start = max(end, start + 1)
        }
        return out
    }

    private static let closers: Set<Character> = ["\"", "”", "’", ")", "]"]

    /// The end index (exclusive, after any closing quotes) of the last sentence
    /// ending in (start, limit] that is followed by whitespace and not inside a span.
    private static func lastSentenceEnd(_ cs: [Character], _ start: Int, _ limit: Int, _ spans: [Range<Int>]) -> Int? {
        var best: Int?
        var i = start
        while i < limit {
            if ".!?".contains(cs[i]) {
                var e = i + 1
                while e < cs.count, closers.contains(cs[e]) { e += 1 }
                if e <= limit, e < cs.count, cs[e].isWhitespace, e > start, inside(e, spans) == nil { best = e }
                i = max(i + 1, e)
            } else {
                i += 1
            }
        }
        return best
    }

    private static func lastWhitespace(_ cs: [Character], _ start: Int, _ limit: Int, _ spans: [Range<Int>]) -> Int? {
        var i = min(limit, cs.count - 1)
        while i > start {
            if cs[i].isWhitespace, inside(i, spans) == nil { return i }
            i -= 1
        }
        return nil
    }

    // MARK: Protected spans

    /// Inline code, URLs and `<…>` autolinks in the paragraph cs[a..<b], as Character
    /// index ranges. A paragraph has no blank line, so code spans cannot cross one.
    private static func protectedSpans(_ cs: [Character], _ a: Int, _ b: Int) -> [Range<Int>] {
        var runs: [(pos: Int, len: Int)] = []
        var j = a
        while j < b {
            if cs[j] == "`" {
                let start = j
                while j < b, cs[j] == "`" { j += 1 }
                runs.append((start, j - start))
            } else {
                j += 1
            }
        }
        var nextSame = [Int](repeating: -1, count: runs.count)
        var last: [Int: Int] = [:]
        for k in stride(from: runs.count - 1, through: 0, by: -1) {
            nextSame[k] = last[runs[k].len] ?? -1
            last[runs[k].len] = k
        }

        var out: [Range<Int>] = []
        var i = a
        var r = 0
        while i < b {
            let c = cs[i]
            if c == "\\" {
                i += 2
                while i < b, cs[i - 1] == "`", cs[i] == "`" { i += 1 }  // the rest of an escaped run is literal
            } else if c == "`" {
                while r < runs.count, runs[r].pos < i { r += 1 }
                guard r < runs.count, runs[r].pos == i else { i += 1; continue }
                let n = runs[r].len
                let k = nextSame[r]
                if k >= 0 {
                    let end = runs[k].pos + n
                    out.append(i..<end)
                    i = end
                    r = k + 1
                } else {
                    i += n
                    r += 1
                }
            } else if c == "<", let end = autolinkEnd(cs, i, b) {
                out.append(i..<end)
                i = end
            } else if c == "h", let end = urlEnd(cs, i, b) {
                out.append(i..<end)
                i = end
            } else {
                i += 1
            }
        }
        return out
    }

    private static func autolinkEnd(_ cs: [Character], _ i: Int, _ b: Int) -> Int? {
        var j = i + 1
        var sawColonOrAt = false
        while j < b {
            let c = cs[j]
            if c == ">" { return sawColonOrAt && j > i + 2 ? j + 1 : nil }
            if c.isWhitespace || c == "<" { return nil }
            if c == ":" || c == "@" { sawColonOrAt = true }
            j += 1
        }
        return nil
    }

    private static func urlEnd(_ cs: [Character], _ i: Int, _ b: Int) -> Int? {
        for prefix in ["http://", "https://"] {
            let p = Array(prefix)
            guard i + p.count < b, Array(cs[i..<(i + p.count)]) == p else { continue }
            // Not the tail of a longer word such as "xhttp://".
            if i > 0, cs[i - 1].isLetter { return nil }
            var j = i + p.count
            while j < b, !cs[j].isWhitespace, cs[j] != ")", cs[j] != ">" { j += 1 }
            // Trailing sentence punctuation is not part of the address.
            while j > i + p.count, ".,;:!?\"'”’".contains(cs[j - 1]) { j -= 1 }
            return j > i + p.count ? j : nil
        }
        return nil
    }
}

extension ProofreadParts {
    /// The parts of what nvim gave: only the selection if there is one, else
    /// the whole buffer; markdown when the file's extension is `.md` or
    /// `.markdown`. Offsets are always into the whole buffer's text, so
    /// suggestions placed in a selection's parts land in the buffer.
    public static func cut(_ source: ProofreadSource, budget: Int) -> [ProofreadPart] {
        let ext = (source.path as NSString).pathExtension.lowercased()
        let isMarkdown = ext == "md" || ext == "markdown"
        guard let selection = source.selection else {
            return cut(source.text, isMarkdown: isMarkdown, budget: budget)
        }
        let text = source.text
        let length = text.utf16.count
        let lower = min(max(selection.lowerBound, 0), length)
        let upper = min(max(selection.upperBound, lower), length)
        let selected = text[String.Index(utf16Offset: lower, in: text) ..< String.Index(utf16Offset: upper, in: text)]
        let shift = text.utf16.distance(from: text.startIndex, to: selected.startIndex)
        return cut(String(selected), isMarkdown: isMarkdown, budget: budget).map {
            ProofreadPart(text: $0.text, startOffset: $0.startOffset + shift, protectedOffsets: $0.protectedOffsets)
        }
    }
}
