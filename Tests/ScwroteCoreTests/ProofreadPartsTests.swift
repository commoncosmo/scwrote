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

struct ProofreadPartsContainerTests {
    private func protectedTexts(_ p: ProofreadPart) -> [String] {
        let u = Array(p.text.utf16)
        return p.protectedOffsets.map { String(decoding: u[$0], as: UTF16.self) }
    }

    @Test func aCutNeverLandsInsideACodeSpan() {
        let parts = ProofreadParts.cut("Say hi. Use `e.g. foo bar` now. Done.", isMarkdown: true, budget: 20)
        #expect(parts.map(\.text) == ["Say hi.", "Use `e.g. foo bar`", "now. Done."])
        #expect(parts[0].protectedOffsets.isEmpty)
        #expect(protectedTexts(parts[1]) == ["`e.g. foo bar`"])
        #expect(parts[2].protectedOffsets.isEmpty)
    }

    @Test func aSpanLongerThanTheBudgetKeepsEveryPieceProtected() {
        let url = "https://example.com/" + String(repeating: "a", count: 10)
        let parts = ProofreadParts.cut("see \(url) end", isMarkdown: true, budget: 10)
        #expect(parts.map(\.text) == ["see", "https://ex", "ample.com/", "aaaaaaaaaa", "end"])
        #expect(parts[0].protectedOffsets.isEmpty)
        for p in parts[1...3] { #expect(p.protectedOffsets == [0..<10]) }
        #expect(parts[4].protectedOffsets.isEmpty)
    }

    @Test func strayBackticksDoNotProtectProseBetweenThem() {
        let parts = ProofreadParts.cut("a `b\n\nc d\n\ne `f", isMarkdown: true, budget: 1000)
        #expect(parts.count == 1)
        #expect(parts[0].protectedOffsets.isEmpty)
    }

    @Test func skipsFencesInNestedListsAndBlockQuotes() {
        let list = "- item\n\n  - nested\n\n    ```\n    code here\n    ```\n\n- next"
        let a = ProofreadParts.cut(list, isMarkdown: true, budget: 1000)
        #expect(a.allSatisfy { !$0.text.contains("code here") })
        #expect(a.contains { $0.text.contains("nested") } && a.contains { $0.text.contains("next") })

        let quote = "> Quote.\n>\n> ```\n> code here\n> ```\n\nAfter."
        let b = ProofreadParts.cut(quote, isMarkdown: true, budget: 1000)
        #expect(b.allSatisfy { !$0.text.contains("code here") })
        #expect(b.contains { $0.text.contains("Quote.") } && b.contains { $0.text.contains("After.") })
    }

    @Test func proofreadsLooseListContinuationsButStillMasksIndentedCode() {
        let list = "- one\n\n    continuation paragraph\n\n- two"
        let a = ProofreadParts.cut(list, isMarkdown: true, budget: 1000)
        #expect(a.contains { $0.text.contains("continuation paragraph") })
        let code = "Text.\n\n    let x = 1\n\nMore."
        let b = ProofreadParts.cut(code, isMarkdown: true, budget: 1000)
        #expect(b.allSatisfy { !$0.text.contains("let x") })
    }
}
