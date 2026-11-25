import Foundation

/// A proposed edit placed at one exact span of the source text.
public struct Suggestion: Equatable, Sendable, Identifiable {
    public let id: Int
    /// UTF-16 offsets in the source text at proofread time.
    public let range: Range<Int>
    /// The exact source text of `range` (not the model's quote).
    public let original: String
    /// The text to put in `range`, with the source's line breaks restored.
    public let replacement: String
    public let reason: String
    /// Whether its quote occurred only once within `SuggestionPlacement.searchWindow`
    /// of it in the whole source text at proofread time, counting text the
    /// model never saw (code blocks, other parts, text outside a selection).
    /// Only then may `SuggestionPlacement.relocate` search for it once its
    /// span no longer holds its text.
    public let searchable: Bool

    public init(
        id: Int, range: Range<Int>, original: String, replacement: String, reason: String, searchable: Bool = true
    ) {
        self.id = id
        self.range = range
        self.original = original
        self.replacement = replacement
        self.reason = reason
        self.searchable = searchable
    }
}

/// Places a model's quoted edits at exact spans of the text, or drops them:
/// an edit is never guessed into place.
///
/// Matching treats any run of whitespace as equal to any other, folds curly
/// and prime quotes to straight ones, ignores whitespace around the quote, and
/// is case-sensitive. A match always starts and ends on Character boundaries.
public enum SuggestionPlacement {
    /// How far (in UTF-16 units) from where a suggestion was its text is
    /// searched for, and copies of its quote are counted.
    public static let searchWindow = 2000

    /// Places each edit in the part, which was cut from `source`. An edit
    /// that changes nothing (after the same folding) is left out. One is
    /// dropped, and counted in `dropped`, when its quote is blank or doesn't
    /// occur exactly once in the part, or its span overlaps a protected
    /// range or an edit kept before it. Kept
    /// suggestions come in document order with ids from `firstID`; ranges are
    /// in the source's UTF-16 offsets. A kept suggestion is `searchable` when
    /// its quote occurs only once within `window` of it in `source`.
    public static func place(
        _ edits: [ProposedEdit], in part: ProofreadPart, source: String, firstID: Int, window: Int = searchWindow
    ) -> (kept: [Suggestion], dropped: Int) {
        let haystack = Folded(part.text)
        let utf16 = Array(part.text.utf16)
        var placed: [(range: Range<Int>, needle: [Character], original: String, replacement: String, reason: String)] = []

        var dropped = 0
        for edit in edits {
            let needle = Folded.needle(edit.original)
            // An edit that changes nothing goes without a word.
            guard needle.isEmpty || needle != Folded.needle(edit.replacement) else { continue }
            let matches = haystack.matches(of: needle)
            guard matches.count == 1, let range = matches.first,
                  !part.protectedOffsets.contains(where: { $0.overlaps(range) }),
                  !placed.contains(where: { $0.range.overlaps(range) })
            else {
                dropped += 1
                continue
            }
            let original = String(decoding: utf16[range], as: UTF16.self)
            let replacement = restoringLineBreaks(
                in: trimmed(edit.replacement, like: edit.original), from: original)
            placed.append((range, needle, original, replacement, edit.reason))
        }

        let kept = placed.sorted { $0.range.lowerBound < $1.range.lowerBound }.enumerated().map { i, p in
            let range = (p.range.lowerBound + part.startOffset)..<(p.range.upperBound + part.startOffset)
            return Suggestion(
                id: firstID + i, range: range,
                original: p.original, replacement: p.replacement, reason: p.reason,
                searchable: matches(of: p.needle, in: source, near: range.lowerBound, window: window).count == 1)
        }
        return (kept, dropped)
    }

    /// Finds the suggestion's text again in `text` (the source as it is now).
    /// If its remembered range still holds exactly its original, on Character
    /// boundaries, that's it: a copy nearby that was there all along (in a
    /// code block, another part, outside a selection) changes nothing.
    /// Otherwise, if it's `searchable`: the matches of its original, folded
    /// as in `place`, that start within `window` UTF-16 units of where it
    /// was. Exactly one gives its range; none or several give nil. One that
    /// isn't searchable (its quote had a copy nearby, perhaps in text the
    /// model never saw) gives nil: the copy found might be the wrong one.
    public static func relocate(_ s: Suggestion, in text: String, window: Int = searchWindow) -> Range<Int>? {
        if isUnchanged(s, in: text) { return s.range }
        guard s.searchable else { return nil }
        let near = matches(of: Folded.needle(s.original), in: text, near: s.range.lowerBound, window: window)
        return near.count == 1 ? near[0] : nil
    }

    /// The matches of `needle` in `text` that start within `window` UTF-16
    /// units of `offset`.
    private static func matches(of needle: [Character], in text: String, near offset: Int, window: Int)
        -> [Range<Int>]
    {
        guard !needle.isEmpty else { return [] }
        let low = offset - window, high = offset + window
        let haystack = Folded(text, from: low, through: high, extraUnits: needle.count)
        return haystack.matches(of: needle).filter { $0.lowerBound >= low && $0.lowerBound <= high }
    }

    /// Whether `text` holds exactly `s.original` at `s.range`, starting and
    /// ending on Character boundaries.
    private static func isUnchanged(_ s: Suggestion, in text: String) -> Bool {
        let utf16 = text.utf16
        guard s.range.lowerBound >= 0, s.range.upperBound <= utf16.count, !s.range.isEmpty else { return false }
        let start = String.Index(utf16Offset: s.range.lowerBound, in: text)
        let end = String.Index(utf16Offset: s.range.upperBound, in: text)
        guard start.samePosition(in: text) != nil, end.samePosition(in: text) != nil else { return false }
        return utf16[start..<end].elementsEqual(s.original.utf16)
    }

    // MARK: Replacement text

    /// The model's quote had surrounding whitespace that the match left out;
    /// the replacement's matching whitespace goes too.
    private static func trimmed(_ replacement: String, like original: String) -> String {
        var r = Substring(replacement)
        if original.first?.isWhitespace == true { r = r.drop(while: \.isWhitespace) }
        if original.last?.isWhitespace == true {
            while r.last?.isWhitespace == true { r = r.dropLast() }
        }
        return String(r)
    }

    /// Where the source span breaks a line after its k-th word, the replacement
    /// breaks after its min(k, word count)-th word, with the source's whole
    /// whitespace run there: trailing spaces (a markdown hard break), the line
    /// break itself and the next line's indentation. No break is added after the
    /// replacement's last word. Without line breaks in the span, the
    /// replacement is returned as given.
    static func restoringLineBreaks(in replacement: String, from source: String) -> String {
        let breaks = tokens(source).enumerated().compactMap { i, token -> (afterWord: Int, text: String)? in
            guard token.isSpace, token.text.contains(where: \.isNewline) else { return nil }
            // Tokens alternate, starting with a word: the space at index i follows word (i + 1) / 2.
            return ((i + 1) / 2, token.text)
        }
        guard !breaks.isEmpty else { return replacement }

        var pieces = tokens(replacement)
        let wordCount = pieces.filter { !$0.isSpace }.count
        for (afterWord, text) in breaks {
            let target = min(afterWord, wordCount)
            guard target > 0, target < wordCount else { continue }
            // The space after the target-th word.
            var seen = 0
            for i in pieces.indices where !pieces[i].isSpace {
                seen += 1
                if seen == target {
                    pieces[i + 1] = (text, true)
                    break
                }
            }
        }
        return pieces.map(\.text).joined()
    }

    /// Maximal runs of whitespace and of non-whitespace, in order.
    private static func tokens(_ s: String) -> [(text: String, isSpace: Bool)] {
        var out: [(text: String, isSpace: Bool)] = []
        for c in s {
            if let last = out.last, last.isSpace == c.isWhitespace {
                out[out.count - 1].text.append(c)
            } else {
                out.append((String(c), c.isWhitespace))
            }
        }
        return out
    }
}

/// A folded copy of a text for matching: each whitespace run is one space,
/// curly and prime quotes are straight. Each folded unit is one Character of
/// the text (or one whitespace run), and remembers its UTF-16 span there.
private struct Folded {
    private(set) var units: [Character] = []
    private var starts: [Int] = []
    private var ends: [Int] = []

    /// Folds `text`. With `from`, Characters starting before that offset are
    /// skipped; with `through`, folding stops `extraUnits` units after the
    /// first unit that starts beyond it, enough for any match starting by then.
    init(_ text: String, from: Int = 0, through: Int = .max, extraUnits: Int = 0) {
        var offset = 0
        var beyond = 0
        for c in text {
            let start = offset
            offset += c.utf16.count
            guard start >= from else { continue }
            if c.isWhitespace, units.last == " " {
                ends[ends.count - 1] = offset
                continue
            }
            if start > through {
                if beyond >= extraUnits { break }
                beyond += 1
            }
            units.append(Folded.fold(c))
            starts.append(start)
            ends.append(offset)
        }
    }

    /// The folded form of a quote, without surrounding whitespace.
    static func needle(_ text: String) -> [Character] {
        var units = Folded(text).units
        if units.last == " " { units.removeLast() }
        if units.first == " " { units.removeFirst() }
        return units
    }

    private static func fold(_ c: Character) -> Character {
        if c.isWhitespace { return " " }
        switch c {
        case "\u{201C}", "\u{201D}", "\u{201E}", "\u{2033}": return "\""
        case "\u{2018}", "\u{2019}", "\u{2032}": return "'"
        default: return c
        }
    }

    /// Every (possibly overlapping) occurrence of `needle`, as UTF-16 ranges of the text.
    func matches(of needle: [Character]) -> [Range<Int>] {
        guard !needle.isEmpty, needle.count <= units.count else { return [] }
        var out: [Range<Int>] = []
        for i in 0...(units.count - needle.count) where units[i] == needle[0] {
            var k = 1
            while k < needle.count, units[i + k] == needle[k] { k += 1 }
            if k == needle.count { out.append(starts[i]..<ends[i + needle.count - 1]) }
        }
        return out
    }
}
