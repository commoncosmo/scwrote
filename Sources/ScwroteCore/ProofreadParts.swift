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

        var ranges: [(Int, Int)] = []
        func emit(_ a: Int, _ b: Int) {
            if b - a <= budget {
                ranges.append((a, b))
            } else {
                ranges.append(contentsOf: splitBySentences(cs, a, b, budget))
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
            let partText = String(cs[a..<b])
            return ProofreadPart(
                text: partText,
                startOffset: utf16At[a],
                protectedOffsets: isMarkdown ? protectedRanges(in: partText) : []
            )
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
        while i < lines.count {
            let line = lines[i]
            let s = content(i)
            if isBlank(cs, line) {
                masked[i] = false
                prevBlankOrStart = true
                i += 1
                continue
            }
            if let fence = openingFence(s) {
                var j = i + 1
                masked[i] = true
                while j < lines.count {
                    masked[j] = true
                    if closesFence(content(j), fence) { j += 1; break }
                    j += 1
                }
                i = j
                prevBlankOrStart = false
                prevIndentedCode = false
                continue
            }
            if (s.hasPrefix("    ") || s.hasPrefix("\t")), prevBlankOrStart || prevIndentedCode {
                masked[i] = true
                prevIndentedCode = true
                prevBlankOrStart = false
                i += 1
                continue
            }
            if prevBlankOrStart, startsHTMLBlock(s) {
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

    private static func openingFence(_ s: String) -> (char: Character, length: Int)? {
        let body = s.drop(while: { $0 == " " })
        guard s.count - body.count <= 3, let first = body.first, first == "`" || first == "~" else { return nil }
        let run = body.prefix(while: { $0 == first }).count
        guard run >= 3 else { return nil }
        if first == "`", body.dropFirst(run).contains("`") { return nil }
        return (first, run)
    }

    private static func closesFence(_ s: String, _ fence: (char: Character, length: Int)) -> Bool {
        let body = s.drop(while: { $0 == " " })
        guard s.count - body.count <= 3 else { return false }
        let run = body.prefix(while: { $0 == fence.char }).count
        guard run >= fence.length else { return false }
        return body.dropFirst(run).allSatisfy { $0.isWhitespace }
    }

    private static func startsHTMLBlock(_ s: String) -> Bool {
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

    /// Splits [a, b) (a paragraph over the budget) into pieces of at most `budget`.
    private static func splitBySentences(_ cs: [Character], _ a: Int, _ b: Int, _ budget: Int) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var start = a
        while start < b {
            while start < b, cs[start].isWhitespace { start += 1 }
            if start >= b { break }
            let limit = start + budget
            var end: Int
            if b <= limit {
                end = b
            } else if let e = lastSentenceEnd(cs, start, limit) {
                end = e
            } else if let w = lastWhitespace(cs, start, limit) {
                end = w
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
    /// ending in (start, limit] that is followed by whitespace.
    private static func lastSentenceEnd(_ cs: [Character], _ start: Int, _ limit: Int) -> Int? {
        var best: Int?
        var i = start
        while i < limit {
            if ".!?".contains(cs[i]) {
                var e = i + 1
                while e < cs.count, closers.contains(cs[e]) { e += 1 }
                if e <= limit, e < cs.count, cs[e].isWhitespace, e > start { best = e }
                i = max(i + 1, e)
            } else {
                i += 1
            }
        }
        return best
    }

    private static func lastWhitespace(_ cs: [Character], _ start: Int, _ limit: Int) -> Int? {
        var i = min(limit, cs.count - 1)
        while i > start {
            if cs[i].isWhitespace { return i }
            i -= 1
        }
        return nil
    }

    // MARK: Protected spans

    /// Inline code, URLs and `<…>` autolinks, as UTF-16 ranges within `text`.
    static func protectedRanges(in text: String) -> [Range<Int>] {
        let u = Array(text.utf16)
        var out: [Range<Int>] = []
        let tick = u16("`")
        var i = 0
        while i < u.count {
            let c = u[i]
            if c == u16("\\") {
                i += 2
            } else if c == tick {
                var n = 0
                while i + n < u.count, u[i + n] == tick { n += 1 }
                var j = i + n
                var closed: Int?
                while j < u.count {
                    if u[j] == tick {
                        var m = 0
                        while j + m < u.count, u[j + m] == tick { m += 1 }
                        if m == n { closed = j + m; break }
                        j += m
                    } else {
                        j += 1
                    }
                }
                if let end = closed {
                    out.append(i..<end)
                    i = end
                } else {
                    i += n
                }
            } else if c == u16("<"), let end = autolinkEnd(u, i) {
                out.append(i..<end)
                i = end
            } else if c == u16("h"), let end = urlEnd(u, i) {
                out.append(i..<end)
                i = end
            } else {
                i += 1
            }
        }
        return out
    }

    private static func isSpace(_ c: UInt16) -> Bool {
        c == 0x20 || (0x09...0x0D).contains(c) || c == 0x85 || c == 0xA0 || c == 0x2028 || c == 0x2029 || c == 0x3000
    }

    private static func autolinkEnd(_ u: [UInt16], _ i: Int) -> Int? {
        var j = i + 1
        var sawColonOrAt = false
        while j < u.count {
            let c = u[j]
            if c == u16(">") { return sawColonOrAt && j > i + 2 ? j + 1 : nil }
            if isSpace(c) || c == u16("<") { return nil }
            if c == u16(":") || c == u16("@") { sawColonOrAt = true }
            j += 1
        }
        return nil
    }

    private static func urlEnd(_ u: [UInt16], _ i: Int) -> Int? {
        for prefix in ["http://", "https://"] {
            let p = Array(prefix.utf16)
            guard i + p.count < u.count, Array(u[i..<(i + p.count)]) == p else { continue }
            // Not the tail of a longer word such as "xhttp://".
            if i > 0, let prev = UnicodeScalar(u[i - 1]), prev.properties.isAlphabetic { return nil }
            var j = i + p.count
            while j < u.count, !isSpace(u[j]), u[j] != u16(")"), u[j] != u16(">") { j += 1 }
            // Trailing sentence punctuation is not part of the address.
            while j > i + p.count, ".,;:!?\"'”’".utf16.contains(u[j - 1]) { j -= 1 }
            return j > i + p.count ? j : nil
        }
        return nil
    }
}

private func u16(_ s: Unicode.Scalar) -> UInt16 { UInt16(s.value) }
