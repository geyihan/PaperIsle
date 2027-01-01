import Foundation
import IsleMarkdown
import Testing

@Suite("代码围栏词法分析")
struct CodeSyntaxTests {
    private enum Fixture {
        static let tagLimit = 32
        static let crlf = "\r\n"
        static let prefix = "前文 \u{20000}" + crlf
        static let literal = "\"cafe\u{0301} \u{20001}\""
        static let shellClippedComment = "# note"
        static let commentSuffix = " \u{20000}"
        static let shellComment = shellClippedComment + commentSuffix
        static let shellBody = "echo " + literal + " | grep -i $ITEM " + shellComment + crlf + "run-next arg"
        static let swiftComment = "// end cafe\u{0301}"
        static let swiftBody = "let count = compute(42) " + swiftComment + crlf + "return count"
        static let sqlBody = "select x // ok -- trailing"
        static let pythonBody = "def work(1) // keep # note"
        static let shellLanguage = "sh"
        static let swiftLanguage = "swift"
        static let sqlLanguage = "sql"
        static let pythonLanguage = "python"
        static let longValidTag = String(repeating: "a", count: tagLimit)
        static let overlongTag = String(repeating: "a", count: tagLimit + 1)
        static let sampleText = "let x = 1"
        static let validTags: [(String, String)] = [
            ("```Swift", "swift"),
            ("```  bash  extra", "bash"),
            ("~~~  C++  ", "c++"),
            ("~~~c#.net_2-0", "c#.net_2-0"),
            ("```" + longValidTag, longValidTag)
        ]
        static let invalidTags: [String] = [
            "",
            "plain",
            "``swift",
            "```",
            "```   ",
            "```caf\u{00E9}",
            "```a/b",
            "```" + overlongTag
        ]
    }

    private func expectTokens(
        _ tokens: [CodeSyntax.Token],
        in text: NSString,
        searchRange: NSRange,
        expected: [(String, CodeSyntax.Role)]
    ) {
        #expect(tokens.count == expected.count)
        for (token, item) in zip(tokens, expected) {
            let expectedRange = text.range(of: item.0, options: .literal, range: searchRange)
            #expect(expectedRange.location != NSNotFound)
            #expect(token.range == expectedRange)
            #expect(token.role == item.1)
        }
    }

    @Test func languageTagValidation() {
        for (opening, expected) in Fixture.validTags {
            #expect(CodeSyntax.language(opening[...]) == expected)
        }
        for opening in Fixture.invalidTags {
            #expect(CodeSyntax.language(opening[...]) == nil)
        }
    }

    @Test func shellTokensOnNonzeroUTF16CRLF() {
        let text = (Fixture.prefix + Fixture.shellBody) as NSString
        let range = NSRange(
            location: Fixture.prefix.utf16.count,
            length: (Fixture.shellBody as NSString).length
        )
        #expect(range.location > 0)

        let tokens = CodeSyntax.tokens(in: text, range: range, language: Fixture.shellLanguage)
        expectTokens(tokens, in: text, searchRange: range, expected: [
            ("echo", .command),
            (Fixture.literal, .string),
            ("grep", .command),
            ("-i", .variable),
            ("$ITEM", .variable),
            (Fixture.shellComment, .comment),
            ("run-next", .command)
        ])

        let lineBreak = text.range(of: Fixture.crlf, options: .literal, range: range)
        if let comment = tokens.first(where: { $0.role == .comment }) {
            #expect(comment.range.location > range.location)
            #expect(NSMaxRange(comment.range) == lineBreak.location)
        }

        let clipped = NSRange(
            location: range.location,
            length: lineBreak.location - range.location - Fixture.commentSuffix.utf16.count
        )
        let clippedTokens = CodeSyntax.tokens(in: text, range: clipped, language: Fixture.shellLanguage)
        if let comment = clippedTokens.last {
            #expect(comment.role == .comment)
            #expect(comment.range == text.range(of: Fixture.shellClippedComment, options: .literal, range: clipped))
            #expect(NSMaxRange(comment.range) == NSMaxRange(clipped))
        } else {
            Issue.record("截断的 Shell 注释应当保留裁剪范围内的内容")
        }
    }

    @Test func nonShellTokensAndCommentsOnNonzeroUTF16CRLF() {
        let swiftText = (Fixture.prefix + Fixture.swiftBody) as NSString
        let swiftRange = NSRange(
            location: Fixture.prefix.utf16.count,
            length: (Fixture.swiftBody as NSString).length
        )
        let swiftTokens = CodeSyntax.tokens(in: swiftText, range: swiftRange, language: Fixture.swiftLanguage)
        expectTokens(swiftTokens, in: swiftText, searchRange: swiftRange, expected: [
            ("let", .keyword),
            ("compute", .command),
            ("42", .numeric),
            (Fixture.swiftComment, .comment),
            ("return", .keyword)
        ])
        let swiftLineBreak = swiftText.range(of: Fixture.crlf, options: .literal, range: swiftRange)
        if let comment = swiftTokens.first(where: { $0.role == .comment }) {
            #expect(NSMaxRange(comment.range) == swiftLineBreak.location)
        }

        let sqlText = (Fixture.prefix + Fixture.sqlBody) as NSString
        let sqlRange = NSRange(
            location: Fixture.prefix.utf16.count,
            length: (Fixture.sqlBody as NSString).length
        )
        expectTokens(
            CodeSyntax.tokens(in: sqlText, range: sqlRange, language: Fixture.sqlLanguage),
            in: sqlText,
            searchRange: sqlRange,
            expected: [
                ("select", .keyword),
                ("-- trailing", .comment)
            ]
        )

        let pythonText = (Fixture.prefix + Fixture.pythonBody) as NSString
        let pythonRange = NSRange(
            location: Fixture.prefix.utf16.count,
            length: (Fixture.pythonBody as NSString).length
        )
        expectTokens(
            CodeSyntax.tokens(in: pythonText, range: pythonRange, language: Fixture.pythonLanguage),
            in: pythonText,
            searchRange: pythonRange,
            expected: [
                ("def", .keyword),
                ("work", .command),
                ("1", .numeric),
                ("# note", .comment)
            ]
        )
    }

    @Test func nilLanguageAndInvalidRangesReturnEmpty() {
        let text = Fixture.sampleText as NSString
        let validRange = NSRange(location: 0, length: text.length)
        #expect(CodeSyntax.tokens(in: text, range: validRange, language: nil).isEmpty)

        let invalidRanges = [
            NSRange(location: -1, length: 4),
            NSRange(location: 0, length: 0),
            NSRange(location: 0, length: -1),
            NSRange(location: text.length, length: 1),
            NSRange(location: text.length + 1, length: 1),
            NSRange(location: 1, length: text.length),
            NSRange(location: 1, length: Int.max)
        ]
        for range in invalidRanges {
            #expect(CodeSyntax.tokens(in: text, range: range, language: Fixture.swiftLanguage).isEmpty)
        }
    }
}
