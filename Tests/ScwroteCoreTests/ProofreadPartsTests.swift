import Testing
@testable import ScwroteCore

struct ProofreadPartsTests {
    private func slice(_ source: String, _ part: ProofreadPart) -> String {
        let u = Array(source.utf16)
        return String(decoding: u[part.startOffset ..< part.startOffset + part.text.utf16.count], as: UTF16.self)
    }

    @Test func keepsParagraphsTogetherUnderTheBudget() {
        let text = "One.\n\nTwo.\n\nThree."
        let parts = ProofreadParts.cut(text, isMarkdown: true, budget: 100)
        #expect(parts.count == 1)
        #expect(parts[0].text == text)
        #expect(parts[0].startOffset == 0)
    }

    @Test func breaksAtBlankLinesWhenTheBudgetIsFull() {
        let parts = ProofreadParts.cut("aaaa\n\nbbbb\n\ncccc", isMarkdown: false, budget: 10)
        #expect(parts.map(\.text) == ["aaaa\n\nbbbb", "cccc"])
    }

    @Test func breaksLongParagraphsAtSentenceEnds() {
        let text = "First one. Second one! Third one? Fourth one."
        let parts = ProofreadParts.cut(text, isMarkdown: false, budget: 25)
        #expect(parts.map(\.text) == ["First one. Second one!", "Third one? Fourth one."])
    }

    @Test func cutsAnOverlongSentenceAtTheBudget() {
        let parts = ProofreadParts.cut(String(repeating: "x", count: 25), isMarkdown: false, budget: 10)
        #expect(parts.map(\.text) == [String(repeating: "x", count: 10), String(repeating: "x", count: 10), "xxxxx"])
        let words = ProofreadParts.cut("alpha beta gamma delta", isMarkdown: false, budget: 12)
        #expect(words.map(\.text) == ["alpha beta", "gamma delta"])
    }

    @Test func offsetsPointBackIntoTheSource() {
        let source = "Say “hi” — now 😀 ok. Next “one” 😀😀 here. More — text.\n\n```\ncode\n```\n\nAfter 😀 it."
        for budget in [8, 15, 30, 1000] {
            let parts = ProofreadParts.cut(source, isMarkdown: true, budget: budget)
            #expect(!parts.isEmpty)
            for p in parts {
                #expect(slice(source, p) == p.text)
                #expect(p.text.count <= max(budget, 1))
            }
        }
    }

    @Test func skipsFencesFrontMatterIndentedCodeAndHTML() {
        let source = """
        ---
        title: x
        ---

        Intro text.

        ```swift
        let a = 1

        still code
        ```

        Middle text.

            indented code

        <div>
        html block
        </div>

        <!-- note -->

        Last text.
        """
        let parts = ProofreadParts.cut(source, isMarkdown: true, budget: 1000)
        #expect(parts.map(\.text) == ["Intro text.", "Middle text.", "Last text."])
        for p in parts { #expect(slice(source, p) == p.text) }
    }

    @Test func unclosedFenceRunsToTheEndAndTildesWork() {
        let parts = ProofreadParts.cut("Before.\n\n~~~~\ncode\n~~~\nmore code", isMarkdown: true, budget: 100)
        #expect(parts.map(\.text) == ["Before."])
    }

    @Test func protectsInlineCodeAndURLs() {
        let text = "Use `a b` and ``x ` y`` see https://example.com/a?b=1. Also [link](http://x.org/p) and <https://auto.link> `open"
        let part = ProofreadParts.cut(text, isMarkdown: true, budget: 1000)[0]
        let u = Array(part.text.utf16)
        let found = part.protectedOffsets.map { String(decoding: u[$0], as: UTF16.self) }
        #expect(found == ["`a b`", "``x ` y``", "https://example.com/a?b=1", "http://x.org/p", "<https://auto.link>"])
    }

    @Test func protectedOffsetsAreUTF16WithinThePart() {
        let part = ProofreadParts.cut("😀 `code` “q”", isMarkdown: true, budget: 100)[0]
        #expect(part.protectedOffsets == [3..<9])
    }

    @Test func plainTextIsNotMasked() {
        let text = "Intro.\n\n```\ncode `x` https://a.b\n```"
        let parts = ProofreadParts.cut(text, isMarkdown: false, budget: 1000)
        #expect(parts.map(\.text) == [text])
        #expect(parts[0].protectedOffsets.isEmpty)
    }

    @Test func emptyAndCodeOnlyTextHaveNoParts() {
        #expect(ProofreadParts.cut("", isMarkdown: true, budget: 100).isEmpty)
        #expect(ProofreadParts.cut("   \n", isMarkdown: true, budget: 100).isEmpty)
        #expect(ProofreadParts.cut("```\ncode\n```\n", isMarkdown: true, budget: 100).isEmpty)
    }
}
