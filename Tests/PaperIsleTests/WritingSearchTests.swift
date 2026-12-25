import Foundation
import Testing
@testable import PaperIsle

@Suite
struct WritingSearchTests {
    private func row(_ title: String, _ body: String) -> WritingSearch.Row {
        WritingSearch.Row(id: UUID(), title: title, body: body)
    }

    @Test func ranksTitlesBeforeBodiesDedupesAndAppliesLimit() {
        let earlyBody = row("晴天", "海岛日记")
        let both = row("海岛日记", "海岛细节")
        let lateBody = row("阴天", "重返海岛")
        let sameTitle = row("海岛日记", "微风")
        let rows = [earlyBody, both, lateBody, sameTitle]

        #expect(
            WritingSearch.matches("海岛", in: rows, limit: 10)
                == [both.id, sameTitle.id, earlyBody.id, lateBody.id]
        )
        #expect(
            WritingSearch.matches("海岛", in: rows, limit: 2)
                == [both.id, sameTitle.id]
        )
    }

    @Test func trimsWhitespaceAndMatchesCaseInsensitiveUnicode() {
        let accent = row("Café \u{1F30A}", "notes")
        let emojiBody = row("夜色", "出发 \u{1F30A}")
        let rows = [emojiBody, accent]

        #expect(WritingSearch.matches("  \nCAFÉ\t\n ", in: rows, limit: 5) == [accent.id])
        #expect(WritingSearch.matches("\u{1F30A}", in: rows, limit: 5) == [accent.id, emojiBody.id])
    }

    @Test func matchesRegexMetacharactersLiterally() {
        let regexBait = row("aaab11", "match")
        let literal = row("note", "a+b(1).*?[0-9]")
        let rows = [regexBait, literal]

        #expect(WritingSearch.matches("a+b(1).*?[0-9]", in: rows, limit: 5) == [literal.id])
    }

    @Test func returnsEmptyArrayWhenNothingMatches() {
        let rows = [row("海岛日记", "晴天")]

        #expect(WritingSearch.matches("不存在", in: rows, limit: 5) == [])
        #expect(WritingSearch.matches("海岛", in: [WritingSearch.Row](), limit: 5) == [])
    }

    @Test func rejectsInvalidLimitBlankTooLongOrControlChars() {
        let rows = [row("海岛日记", "正文")]
        let tooLong = String(repeating: "a", count: WritingSearch.maxQuery + 1)

        #expect(WritingSearch.matches("海岛", in: rows, limit: 0) == nil)
        #expect(WritingSearch.matches("海岛", in: rows, limit: -3) == nil)
        #expect(WritingSearch.matches("", in: rows, limit: 5) == nil)
        #expect(WritingSearch.matches(" \t\n ", in: rows, limit: 5) == nil)
        #expect(WritingSearch.matches(tooLong, in: rows, limit: 5) == nil)
        #expect(WritingSearch.matches("a\u{0007}b", in: rows, limit: 5) == nil)
    }
}
