import Foundation
import Testing
@testable import PaperIsle

@Suite
struct MaterialExcerptTests {
    @Test
    func trimsTermAndMatchesFirstOccurrenceCaseInsensitively() throws {
        let excerpt = try #require(
            MaterialExcerpt.find("  GO\n ", in: "Go fast, go far, GO home.")
        )

        #expect(excerpt.text == "Go fast, go far, GO home.")
        #expect(excerpt.hit == NSRange(location: 0, length: 2))
        #expect((excerpt.text as NSString).substring(with: excerpt.hit) == "Go")
    }

    @Test
    func truncatesLongContextWithEllipsesIncludedInHitOffset() throws {
        let prefix = String(repeating: "甲", count: 35)
        let suffix = String(repeating: "乙", count: 35)
        let body = "\(prefix)摘要\(suffix)"

        let excerpt = try #require(MaterialExcerpt.find("摘要", in: body))
        let expectedLocation = MaterialExcerpt.ellipsis.utf16.count + MaterialExcerpt.contextRadius

        #expect(excerpt.text.hasPrefix(MaterialExcerpt.ellipsis))
        #expect(excerpt.text.hasSuffix(MaterialExcerpt.ellipsis))
        #expect(excerpt.text.count == MaterialExcerpt.contextRadius * 2 + 4)
        #expect(excerpt.hit == NSRange(location: expectedLocation, length: 2))
        #expect((excerpt.text as NSString).substring(with: excerpt.hit) == "摘要")
    }

    @Test
    func computesUTF16HitOffsetAfterFamilyEmojiForChineseAndStandaloneEmoji() throws {
        let body = "前👨‍👩‍👧‍👦中文字🚀尾"

        let chineseExcerpt = try #require(MaterialExcerpt.find("中文", in: body))
        #expect(chineseExcerpt.text == body)
        #expect(chineseExcerpt.hit == NSRange(location: 12, length: 2))
        #expect((chineseExcerpt.text as NSString).substring(with: chineseExcerpt.hit) == "中文")

        let emojiExcerpt = try #require(MaterialExcerpt.find("🚀", in: body))
        #expect(emojiExcerpt.text == body)
        #expect(emojiExcerpt.hit == NSRange(location: 15, length: 2))
        #expect((emojiExcerpt.text as NSString).substring(with: emojiExcerpt.hit) == "🚀")
    }

    @Test
    func preservesComposedCharacterBoundariesDuringTruncation() throws {
        let leading = String(repeating: "e\u{0301}", count: 30)
        let trailing = String(repeating: "👨‍👩‍👧‍👦", count: 30)
        let body = "\(leading)Target\(trailing)"

        let excerpt = try #require(MaterialExcerpt.find("target", in: body))
        let expectedLeading = String(repeating: "e\u{0301}", count: MaterialExcerpt.contextRadius)
        let expectedTrailing = String(repeating: "👨‍👩‍👧‍👦", count: MaterialExcerpt.contextRadius)
        let expectedText = "\(MaterialExcerpt.ellipsis)\(expectedLeading)Target\(expectedTrailing)\(MaterialExcerpt.ellipsis)"
        let expectedLocation = MaterialExcerpt.ellipsis.utf16.count + expectedLeading.utf16.count

        #expect(excerpt.text == expectedText)
        #expect(excerpt.hit == NSRange(location: expectedLocation, length: 6))
        #expect((excerpt.text as NSString).substring(with: excerpt.hit) == "Target")
    }

    @Test
    func rejectsInvalidTermsAndMissingMatches() {
        let overlongTerm = String(repeating: "a", count: MaterialExcerpt.maxTermLength + 1)
        let longBody = String(repeating: "a", count: MaterialExcerpt.maxTermLength + 10)

        #expect(MaterialExcerpt.find("", in: "hello") == nil)
        #expect(MaterialExcerpt.find(" \t\n ", in: "hello") == nil)
        #expect(MaterialExcerpt.find(overlongTerm, in: longBody) == nil)
        #expect(MaterialExcerpt.find("a\nb", in: "a\nb") == nil)
        #expect(MaterialExcerpt.find("a\u{0000}b", in: "a\u{0000}b") == nil)
        #expect(MaterialExcerpt.find("👨‍👩‍👧‍👦", in: "前👨‍👩‍👧‍👦后") == nil)
        #expect(MaterialExcerpt.find("missing", in: "hello") == nil)
    }
}
