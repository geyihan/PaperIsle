import Foundation
import Testing
@testable import PaperIsle

@Suite struct MarkdownListIndentTests {
    @Test func roundtripAndUTF16() throws {
        let text = "- item\n- [ ] todo\n1. first"
        for cursor in [0, 13, 21] {
            let selection = NSRange(location: cursor, length: 0)
            let indent = try #require(try MarkdownListIndent.edit(in: text, selection: selection, outdent: false))
            let indented = try indent.applying(to: text)
            #expect(indent.selection == NSRange(location: cursor + 2, length: 0))
            let outdent = try #require(try MarkdownListIndent.edit(in: indented, selection: indent.selection, outdent: true))
            #expect(try outdent.applying(to: indented) == text)
            #expect(outdent.selection == selection)
        }
        let whole = NSRange(location: 0, length: (text as NSString).length)
        let indent = try #require(try MarkdownListIndent.edit(in: text, selection: whole, outdent: false))
        let indented = try indent.applying(to: text)
        #expect(indented == "  - item\n  - [ ] todo\n  1. first")
        #expect(indent.selection == NSRange(location: 2, length: 30))
        let outdent = try #require(try MarkdownListIndent.edit(in: indented, selection: indent.selection, outdent: true))
        #expect(try outdent.applying(to: indented) == text)
        #expect(outdent.selection == whole)
    }

    @Test func emojiSelectionMapping() throws {
        let text = "- 😀\n- 👍🏽"
        let selection = NSRange(location: 2, length: 9)
        let indent = try #require(try MarkdownListIndent.edit(in: text, selection: selection, outdent: false))
        let indented = try indent.applying(to: text)
        #expect(indented == "  - 😀\n  - 👍🏽")
        #expect(indent.selection == NSRange(location: 4, length: 11))
        let outdent = try #require(try MarkdownListIndent.edit(in: indented, selection: indent.selection, outdent: true))
        #expect(try outdent.applying(to: indented) == text)
        #expect(outdent.selection == selection)
    }

    @Test func multiSelectAndTrailingColumnZero() throws {
        let plain = "- a\nplain"
        let indentPlain = try #require(try MarkdownListIndent.edit(in: plain, selection: .init(location: 0, length: 4), outdent: false))
        #expect(try indentPlain.applying(to: plain) == "  - a\nplain")
        #expect(indentPlain.selection == NSRange(location: 2, length: 4))

        let list = "- a\n- b"
        let indentList = try #require(try MarkdownListIndent.edit(in: list, selection: .init(location: 2, length: 2), outdent: false))
        #expect(try indentList.applying(to: list) == "  - a\n- b")
        #expect(indentList.selection == NSRange(location: 4, length: 2))

        let nested = "- parent\n  - child"
        let outdentNested = try #require(try MarkdownListIndent.edit(in: nested, selection: .init(location: 0, length: 18), outdent: true))
        #expect(try outdentNested.applying(to: nested) == "- parent\n- child")
        #expect(outdentNested.selection == NSRange(location: 0, length: 16))
    }

    @Test func tabAndSpaceOutdent() throws {
        let tabbed = "\t- a"
        let indent = try #require(try MarkdownListIndent.edit(in: tabbed, selection: .init(location: 1, length: 0), outdent: false))
        #expect(try indent.applying(to: tabbed) == "  \t- a")
        #expect(indent.selection == NSRange(location: 3, length: 0))

        let doubleTab = "\t\t- a"
        let outDoubleTab = try #require(try MarkdownListIndent.edit(in: doubleTab, selection: .init(location: 2, length: 0), outdent: true))
        #expect(try outDoubleTab.applying(to: doubleTab) == "\t- a")
        #expect(outDoubleTab.selection == NSRange(location: 1, length: 0))

        let tabSpace = "\t - a"
        let outTabSpace = try #require(try MarkdownListIndent.edit(in: tabSpace, selection: .init(location: 2, length: 0), outdent: true))
        #expect(try outTabSpace.applying(to: tabSpace) == " - a")
        #expect(outTabSpace.selection == NSRange(location: 1, length: 0))

        let threeSpaces = "   - a"
        let outSpaces = try #require(try MarkdownListIndent.edit(in: threeSpaces, selection: .init(location: 1, length: 0), outdent: true))
        #expect(try outSpaces.applying(to: threeSpaces) == " - a")
        #expect(outSpaces.selection == NSRange(location: 0, length: 0))

        #expect(try MarkdownListIndent.edit(in: "- a", selection: .init(location: 0, length: 0), outdent: true) == nil)
    }

    @Test func crlfPreserved() throws {
        let text = "- a\r\n- [x] b\r\n2. c"
        let all = NSRange(location: 0, length: (text as NSString).length)
        let indent = try #require(try MarkdownListIndent.edit(in: text, selection: all, outdent: false))
        let indented = try indent.applying(to: text)
        #expect(indented == "  - a\r\n  - [x] b\r\n  2. c")
        #expect(indent.selection == NSRange(location: 2, length: 22))
        let outdent = try #require(try MarkdownListIndent.edit(in: indented, selection: indent.selection, outdent: true))
        #expect(try outdent.applying(to: indented) == text)
        #expect(outdent.selection == all)

        let firstLine = try #require(try MarkdownListIndent.edit(in: text, selection: .init(location: 0, length: 5), outdent: false))
        #expect(try firstLine.applying(to: text) == "  - a\r\n- [x] b\r\n2. c")
        #expect(firstLine.selection == NSRange(location: 2, length: 5))
        #expect(try MarkdownListIndent.edit(in: "- a\r\n", selection: .init(location: 5, length: 0), outdent: false) == nil)
    }

    @Test func fencedCodeAndSkippedLines() throws {
        let fenced = "```md\n- code\n```\n- real"
        for cursor in [0, 6, 13] {
            #expect(try MarkdownListIndent.edit(in: fenced, selection: .init(location: cursor, length: 0), outdent: false) == nil)
        }
        let afterFence = try #require(try MarkdownListIndent.edit(in: fenced, selection: .init(location: 17, length: 0), outdent: false))
        #expect(try afterFence.applying(to: fenced) == "```md\n- code\n```\n  - real")
        #expect(afterFence.selection == NSRange(location: 19, length: 0))
        #expect(try MarkdownListIndent.edit(in: fenced, selection: .init(location: 13, length: 10), outdent: false) == nil)

        for skipped in ["", "hello", "> - quoted", "---", "- - -", "- a\nplain", "- a\n\n- b", "- a\n---", "- a\n> - b"] {
            let range = NSRange(location: 0, length: (skipped as NSString).length)
            #expect(try MarkdownListIndent.edit(in: skipped, selection: range, outdent: false) == nil)
        }
    }

    @Test func outOfRangeAndInvalidBoundary() {
        #expect(throws: (any Error).self) {
            try MarkdownListIndent.edit(in: "- a", selection: .init(location: 4, length: 0), outdent: false)
        }
        #expect(throws: (any Error).self) {
            try MarkdownListIndent.edit(in: "- a", selection: .init(location: -1, length: 0), outdent: false)
        }
        #expect(throws: (any Error).self) {
            try MarkdownListIndent.edit(in: "- a", selection: .init(location: 0, length: -1), outdent: false)
        }
        #expect(throws: (any Error).self) {
            try MarkdownListIndent.edit(in: "- a\r\n", selection: .init(location: 4, length: 0), outdent: false)
        }
        #expect(throws: (any Error).self) {
            try MarkdownListIndent.edit(in: "- 😀", selection: .init(location: 3, length: 0), outdent: false)
        }
    }
}
