import Testing
@testable import ScwroteCore

struct SuggestionPlacementTests {
    private func part(_ text: String, at start: Int = 0, protected: [Range<Int>] = []) -> ProofreadPart {
        ProofreadPart(text: text, startOffset: start, protectedOffsets: protected)
    }

    private func edit(_ original: String, _ replacement: String, _ reason: String = "Fix") -> ProposedEdit {
        ProposedEdit(original: original, replacement: replacement, reason: reason)
    }

    /// Places in a source that is the part's text, preceded by as many
    /// spaces as its start offset.
    private func place(_ edits: [ProposedEdit], in part: ProofreadPart, firstID: Int)
        -> (kept: [Suggestion], dropped: Int)
    {
        SuggestionPlacement.place(
            edits, in: part, source: String(repeating: " ", count: part.startOffset) + part.text, firstID: firstID)
    }

    private func slice(_ text: String, _ range: Range<Int>) -> String {
        let u = Array(text.utf16)
        return String(decoding: u[range], as: UTF16.self)
    }

    @Test func placesAUniqueQuote() {
        let result = place([edit("teh cat", "the cat", "Spelling")], in: part("I saw teh cat."), firstID: 7)
        #expect(result.dropped == 0)
        #expect(result.kept == [
            Suggestion(id: 7, range: 6..<13, original: "teh cat", replacement: "the cat", reason: "Spelling"),
        ])

        // Ranges are in the source's offsets: the part's start is added.
        let shifted = place([edit("teh cat", "the cat")], in: part("I saw teh cat.", at: 100), firstID: 0)
        #expect(shifted.kept.map(\.range) == [106..<113])
    }

    @Test func dropsMissingAndRepeatedQuotes() {
        let repeated = place([edit("teh", "the")], in: part("teh dog and teh cat"), firstID: 0)
        #expect(repeated.kept.isEmpty)
        #expect(repeated.dropped == 1)

        let mixed = place(
            [edit("teh", "the"), edit("bird", "Bird"), edit("teh cat", "the cat")],
            in: part("teh dog and teh cat"), firstID: 0)
        #expect(mixed.kept.map(\.original) == ["teh cat"])
        #expect(mixed.dropped == 2)

        // Overlapping occurrences count as repeats too.
        let overlapping = place([edit("aa", "a")], in: part("aaa"), firstID: 0)
        #expect(overlapping.dropped == 1)
    }

    @Test func dropsNoOpsAndOverlaps() {
        let result = place(
            [
                edit("quick brown", "quick brown"),
                edit("quick brown", "quick\n  brown"),       // same after whitespace folding
                edit("\"jumps\"", "“jumps”"),                 // same after quote folding
                edit("quick brown", "fast brown"),
                edit("brown fox", "brown wolf"),             // overlaps the kept one
                edit("fox", "wolf"),
            ],
            in: part("The quick brown fox \"jumps\"."), firstID: 3)
        #expect(result.kept.map(\.original) == ["quick brown", "fox"])
        #expect(result.kept.map(\.id) == [3, 4])
        // Only the overlap couldn't be placed: no-ops go without a word.
        #expect(result.dropped == 1)
    }

    @Test func dropsEditsTouchingInlineCodeOrURLs() {
        let text = "Run `ls -la` or see https://example.com now."
        let parts = ProofreadParts.cut(text, isMarkdown: true, budget: 1000)
        #expect(parts.count == 1)
        let result = place(
            [
                edit("Run `ls -la`", "Run `ls -l`"),
                edit("see https://example.com", "visit https://example.com"),
                edit("com now", "com today"),
                edit("Run", "Execute"),
                edit("or see", "or visit"),
            ],
            in: parts[0], firstID: 0)
        #expect(result.kept.map(\.original) == ["Run", "or see"])
        #expect(result.dropped == 3)
    }

    @Test func matchesAcrossAHardLineBreak() {
        let text = "Keep files outside\nthe browser here."
        let result = place(
            [edit("files outside the browser", "files outside of the browser")], in: part(text), firstID: 0)
        let s = try! #require(result.kept.first)
        #expect(s.original == "files outside\nthe browser")
        #expect(slice(text, s.range) == "files outside\nthe browser")
        #expect(s.replacement == "files outside\nof the browser")
    }

    @Test func placesAcrossCurlyQuotesAndEmDashes() {
        let text = "She said “It’s — fine” and left."
        let result = place([edit("\"It's — fine\"", "\"It's fine\"")], in: part(text), firstID: 0)
        let s = try! #require(result.kept.first)
        #expect(s.original == "“It’s — fine”")
        #expect(slice(text, s.range) == "“It’s — fine”")
        #expect(s.replacement == "\"It's fine\"")

        let low = place([edit("'tis ″so″", "'tis so")], in: part("„Yes” ‘tis \"so\""), firstID: 0)
        #expect(low.kept.map(\.original) == ["‘tis \"so\""])
    }

    @Test func keepsLineBreaksInTheReplacement() {
        func replaced(_ text: String, _ original: String, _ replacement: String) -> String? {
            place([edit(original, replacement)], in: part(text), firstID: 0).kept.first?.replacement
        }
        #expect(replaced("a b\nc d", "a b c d", "a B c d") == "a B\nc d")
        // The next line's indentation comes along.
        #expect(replaced("one two\n    three four", "one two three four", "one 2 three four") == "one 2\n    three four")
        // Word counts, not positions: a dropped word moves the break left.
        #expect(replaced("a b c\nd e", "a b c d e", "a c d e") == "a c d\ne")
        // Capped at the replacement's words, never a trailing break.
        #expect(replaced("a b c\nd", "a b c d", "x y") == "x y")
        #expect(replaced("a b\nc d", "a b c d", "x") == "x")
        // CRLF and blank lines are kept as the source has them.
        #expect(replaced("a b\r\nc d", "a b c d", "a B c d") == "a B\r\nc d")
        #expect(replaced("a b\n\nc d", "a b c d", "a B c d") == "a B\n\nc d")
        // A markdown hard break (trailing spaces before the newline) is kept.
        #expect(replaced("a b  \nc d", "a b c d", "a B c d") == "a B  \nc d")
        // Without line breaks in the source, the replacement is used as given.
        #expect(replaced("a b c d", "a b c d", "a B\nc d") == "a B\nc d")
    }

    @Test func relocatesAfterTextInsertedAbove() {
        let text = "First line.\nI saw teh cat today.\n"
        let s = try! #require(place([edit("teh cat", "the cat")], in: part(text), firstID: 0).kept.first)
        let inserted = String(repeating: "x", count: 39) + "\n" + text
        #expect(SuggestionPlacement.relocate(s, in: inserted) == (s.range.lowerBound + 40)..<(s.range.upperBound + 40))
        #expect(SuggestionPlacement.relocate(s, in: text) == s.range)
        // A match starting at the window's edge is found whole.
        #expect(SuggestionPlacement.relocate(s, in: "xxxxx" + text, window: 5) == (s.range.lowerBound + 5)..<(s.range.upperBound + 5))
    }

    @Test func relocateFailsWhenTheQuoteIsGone() {
        let text = "I saw teh cat today."
        let s = try! #require(place([edit("teh cat", "the cat")], in: part(text), firstID: 0).kept.first)
        #expect(SuggestionPlacement.relocate(s, in: "I saw the cat today.") == nil)
        #expect(SuggestionPlacement.relocate(s, in: "") == nil)
    }

    @Test func relocateFailsWhenRepeatedNearby() {
        let text = "I saw teh cat today."
        let s = try! #require(place([edit("teh cat", "the cat")], in: part(text), firstID: 0).kept.first)
        #expect(SuggestionPlacement.relocate(s, in: "teh cat. " + text) == nil)
        // A copy beyond the window doesn't count.
        let far = text + String(repeating: " ", count: 100) + "teh cat"
        #expect(SuggestionPlacement.relocate(s, in: far, window: 50) == s.range)
        // Neither does a lone copy that's moved beyond it.
        #expect(SuggestionPlacement.relocate(s, in: String(repeating: "x", count: 100) + text, window: 50) == nil)
    }

    /// The remembered span still holding exactly the quoted text is taken as
    /// is: a copy nearby (a code block, the next part, text outside a
    /// selection) that was there all along doesn't make it out of date.
    @Test func relocateKeepsTheRememberedSpanWhenItStillHoldsTheText() {
        let text = "I saw teh cat.\n\n```\nteh cat\n```"
        let s = Suggestion(id: 1, range: 6..<13, original: "teh cat", replacement: "the cat", reason: "")
        #expect(SuggestionPlacement.relocate(s, in: text) == 6..<13)
        // The text at the span changed: searched for, and two copies are too many.
        #expect(SuggestionPlacement.relocate(s, in: "I saw a teh cat.\n\n```\nteh cat\n```") == nil)
        // Moved, with one copy left nearby: found by the search as before.
        #expect(SuggestionPlacement.relocate(s, in: "Then I saw teh cat.") == 11..<18)
    }

    /// A quote with a copy nearby in the source, even one outside the part
    /// (here in a fenced code block, never sent to the model), isn't
    /// searched for once its span changes: the copy found could be the wrong
    /// one. Only the exact span still holding the text counts.
    @Test func aQuoteRepeatedNearbyInTheSourceIsNotSearchedFor() {
        let source = "# Notes on teh editor\n\nSome prose here.\n\n```\nteh quick brown fox\n```"
        let parts = ProofreadParts.cut(source, isMarkdown: true, budget: 3000)
        let placed = SuggestionPlacement.place([edit("teh", "the")], in: parts[0], source: source, firstID: 1)
        let s = try! #require(placed.kept.first)
        #expect(s.range == 11..<14)
        #expect(!s.searchable)
        #expect(SuggestionPlacement.relocate(s, in: source) == s.range)
        // Fixed by hand: out of date, not moved to the code block.
        #expect(SuggestionPlacement.relocate(s, in: source.replacingOccurrences(of: "on teh", with: "on the")) == nil)
        // Moved: out of date too.
        #expect(SuggestionPlacement.relocate(s, in: "Intro.\n" + source) == nil)
    }

    @Test func aQuoteAloneNearbyInTheSourceIsSearchedFor() {
        let source = "I saw teh cat.\n\n```\nthe cat\n```"
        let parts = ProofreadParts.cut(source, isMarkdown: true, budget: 3000)
        let s = try! #require(
            SuggestionPlacement.place([edit("teh cat", "the cat")], in: parts[0], source: source, firstID: 1).kept.first)
        #expect(s.searchable)
        #expect(SuggestionPlacement.relocate(s, in: "Intro.\n" + source) == 13..<20)

        // A copy beyond the window doesn't count.
        let far = source + String(repeating: " ", count: 100) + "teh cat"
        let distant = try! #require(SuggestionPlacement.place(
            [edit("teh cat", "the cat")], in: parts[0], source: far, firstID: 1, window: 50).kept.first)
        #expect(distant.searchable)
        let near = try! #require(SuggestionPlacement.place(
            [edit("teh cat", "the cat")], in: parts[0], source: far, firstID: 1).kept.first)
        #expect(!near.searchable)
    }

    /// A span that matches by UTF-16 units but starts inside a Character
    /// (here a combining accent's base) isn't taken.
    @Test func relocateIgnoresARememberedSpanInsideACharacter() {
        let text = "e\u{301}teh"
        let s = Suggestion(id: 1, range: 1..<5, original: "\u{301}teh", replacement: "the", reason: "")
        #expect(SuggestionPlacement.relocate(s, in: text) == nil)
        // Past the end of the text: searched for.
        let gone = Suggestion(id: 2, range: 40..<43, original: "teh", replacement: "the", reason: "")
        #expect(SuggestionPlacement.relocate(gone, in: "a teh") == 2..<5)
    }

    @Test func relocateMatchesAcrossChangedWhitespace() {
        let text = "Keep files outside\nthe browser here."
        let s = try! #require(place(
            [edit("files outside the browser", "files outside of the browser")], in: part(text), firstID: 0).kept.first)
        let reflowed = "Keep files outside the\nbrowser here."
        let r = try! #require(SuggestionPlacement.relocate(s, in: reflowed))
        #expect(slice(reflowed, r) == "files outside the\nbrowser")
    }

    // MARK: Edge cases

    @Test func countsUTF16AndRespectsGraphemes() {
        let text = "😀 teh cat 😀"
        let result = place([edit("teh cat", "the cat"), edit("😀 teh", "😀 the")], in: part(text), firstID: 0)
        #expect(result.kept.map(\.range) == [3..<10])
        #expect(result.dropped == 1)  // overlaps the first
        #expect(place([edit("😀 teh", "😀 the")], in: part(text), firstID: 0).kept.map(\.range) == [0..<6])

        // "cafe" never matches inside "café" written with a combining accent.
        let accented = "cafe\u{301} or cafe"
        let cafe = place([edit("cafe", "Cafe")], in: part(accented), firstID: 0)
        #expect(cafe.kept.map(\.range) == [9..<13])
    }

    @Test func dropsEmptyAndBlankQuotes() {
        let result = place([edit("", "x"), edit("  \n", "x")], in: part("Some text."), firstID: 0)
        #expect(result.kept.isEmpty)
        #expect(result.dropped == 2)
    }

    @Test func ignoresSurroundingWhitespaceInTheQuote() {
        let text = "I saw teh\u{00A0}cat."
        let result = place([edit(" teh cat\n", " the cat\n")], in: part(text), firstID: 0)
        let s = try! #require(result.kept.first)
        #expect(s.range == 6..<13)
        #expect(s.original == "teh\u{00A0}cat")
        #expect(s.replacement == "the cat")
    }

    @Test func placesAcrossCRLF() {
        let text = "One teh\r\ncat here."
        let s = try! #require(place([edit("teh cat", "the cat")], in: part(text, at: 5), firstID: 0).kept.first)
        #expect(s.range == 9..<17)
        #expect(s.original == "teh\r\ncat")
        #expect(s.replacement == "the\r\ncat")
    }

    @Test func keepsSuggestionsInDocumentOrder() {
        let result = place(
            [edit("cat", "dog"), edit("I saw", "I spotted")], in: part("I saw a cat."), firstID: 1)
        #expect(result.kept.map(\.original) == ["I saw", "cat"])
        #expect(result.kept.map(\.id) == [1, 2])
    }
}
