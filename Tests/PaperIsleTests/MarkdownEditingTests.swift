import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct MarkdownEditingTests {
    private func full(_ text: String) -> NSRange { NSRange(location: 0, length: text.utf16.count) }

    @Test func wrapAndToggleAtUTF16Offsets() throws {
        let input = "正文👍🏽e\u{301}行末"
        let selected = (input as NSString).range(of: "👍🏽e\u{301}")
        for style in [MarkdownFormat.bold, .italic, .code] {
            let edit = try style.edit(in: input, selection: selected)
            let decorated = try edit.applying(to: input)
            #expect((decorated as NSString).substring(with: edit.selection) == "👍🏽e\u{301}")
            let toggle = try style.edit(in: decorated, selection: edit.selection)
            #expect(try toggle.applying(to: decorated).utf8.elementsEqual(input.utf8))
            #expect(toggle.selection == selected)
            let includingMarkers = NSRange(location: selected.location, length: edit.replacement.utf16.count)
            let whole = try style.edit(in: decorated, selection: includingMarkers)
            #expect(try whole.applying(to: decorated) == input)
        }
    }

    @Test func insertionPointAndInvalidSelection() throws {
        let caret = NSRange(location: 0, length: 0)
        let insert = try MarkdownFormat.bold.edit(in: "", selection: caret)
        #expect(try insert.applying(to: "") == "****")
        #expect(insert.selection == NSRange(location: 2, length: 0))
        let undo = try MarkdownFormat.bold.edit(in: insert.replacement, selection: insert.selection)
        #expect(try undo.applying(to: insert.replacement) == "")
        for invalid in [NSRange(location: NSNotFound, length: 0), NSRange(location: 0, length: Int.max),
                        NSRange(location: -1, length: 0), NSRange(location: 0, length: -1),
                        NSRange(location: 1, length: 0), NSRange(location: 0, length: 2)] {
            #expect(throws: Problem.self) { try MarkdownFormat.bold.edit(in: "👍🏽", selection: invalid) }
        }
        #expect(throws: Problem.self) { try MarkdownFormat.italic.edit(in: "A\nB", selection: full("A\nB")) }
        #expect(throws: Problem.self) { try MarkdownFormat.code.edit(in: "a\u{60}b", selection: full("a\u{60}b")) }
    }

    @Test func blockChangesPreserveSelectedRowsAndBlankSeparators() throws {
        let input = "原有\r\n一级\r\n\r\n二级\r\n末行"
        let selected = (input as NSString).range(of: "一级\r\n\r\n二级\r\n")
        for style in [MarkdownFormat.section, .quote, .list] {
            let edit = try style.edit(in: input, selection: selected)
            let next = try edit.applying(to: input)
            #expect(next == "原有\r\n\(style.rawValue)一级\r\n\r\n\(style.rawValue)二级\r\n末行")
            let undo = try style.edit(in: next, selection: edit.selection)
            #expect(try undo.applying(to: next) == input)
            #expect(undo.selection == selected)
        }
    }

    @Test("批量行级格式只作用于正文，多张表格及分隔行不变，切换时忽略表格")
    func formatAroundTables() throws {
        let first = "类别 | 进度\r\n:--- | ---:\r\n𠮷e\u{301}\\|字 | 已完成"
        let second = "| 单列表头 |\n| --- |"
        let middle = "\r\n" + first + "\n\n" + second + "\r\n"
        let input = "前文" + middle + "后文"
        for style in [MarkdownFormat.title, .section, .subsection, .quote, .list, .task] {
            let edit = try style.edit(in: input, selection: full(input))
            let result = try edit.applying(to: input)
            let selected = "前文" + middle + style.rawValue + "后文"
            #expect(result.utf8.elementsEqual((style.rawValue + selected).utf8))
            #expect((result as NSString).substring(with: edit.selection).utf8.elementsEqual(selected.utf8))
            #expect(try MarkdownTable.parse(result).count == 2)
            let again = try style.edit(in: result, selection: edit.selection)
            let expected = style == .task ? result : input
            #expect(try again.applying(to: result).utf8.elementsEqual(expected.utf8))
        }
    }

    @Test("局部选中和光标位于表格时仍按完整表格保护，普通竖线文字可以设格式")
    func partialTableSelection() throws {
        let source = "| 书名 | 价格 |\r\n| --- | ---: |\n| 春天 | 12 |\r\n\r\n普通 | 文字"
        let table = try #require(MarkdownTable.parse(source).first)
        let part = (source as NSString).range(of: "春天")
        let rest = NSRange(part.location..<source.utf16.count)
        for style in [MarkdownFormat.title, .section, .subsection, .quote, .list, .task] {
            let carets = table.lineRanges.map { NSRange(location: NSMaxRange($0), length: .zero) }
            for selection in [table.range, part] + carets {
                let edit = try style.edit(in: source, selection: selection)
                #expect(try edit.applying(to: source) == source)
                #expect(edit.selection == selection)
            }
            let edit = try style.edit(in: source, selection: rest)
            let expected = source.replacingOccurrences(of: "普通", with: style.rawValue + "普通")
            #expect(try edit.applying(to: source) == expected)
            #expect(edit.selection.location == rest.location)
            #expect(NSMaxRange(edit.selection) == expected.utf16.count)
        }
    }

    @Test func blockTogglesPrefixesWithoutDuplicatingOrSkippingLastLine() throws {
        let text = "# 一级\n## 二级\n> 引用\n- 列表\n正文"
        let edit = try MarkdownFormat.section.edit(in: text, selection: full(text))
        #expect(try edit.applying(to: text) == "## 一级\n## 二级\n## 引用\n## 列表\n## 正文")
        let line = "文末\n"
        let last = try MarkdownFormat.subsection.edit(in: line, selection: NSRange(location: line.utf16.count, length: 0))
        #expect(try last.applying(to: line) == "文末\n### ")
        #expect(last.selection.location == line.utf16.count + MarkdownFormat.subsection.rawValue.utf16.count)
        let first = try MarkdownFormat.list.edit(in: "", selection: full(""))
        #expect(try first.applying(to: "") == "- ")
        let middle = try MarkdownFormat.quote.edit(in: "甲\n乙", selection: NSRange(location: 1, length: 0))
        #expect(try middle.applying(to: "甲\n乙") == "> 甲\n乙")
    }

    @Test func searchMatchesLiteralWholeCharactersWithOptionalCase() throws {
        let input = "👍🏽开发开 发 A.b A.B a.b"
        let literal = try MarkdownLookup(in: input, query: "a.b", matchCase: false)
        #expect(literal.hits.count == 3)
        #expect(literal.first(atOrAfter: input.utf16.count) == 0)
        #expect(literal.first(atOrAfter: NSMaxRange(literal.hits[0])) == 1)
        #expect(try MarkdownLookup(in: input, query: "a.b", matchCase: true).hits.count == 1)
        #expect(try MarkdownLookup(in: input, query: "👍", matchCase: false).hits.isEmpty)
        #expect(try MarkdownLookup(in: input, query: "👍🏽", matchCase: false).hits.count == 1)
        let item = try literal.replace(in: input, at: 1, with: "行")
        #expect(try item.applying(to: input) == "👍🏽开发开 发 A.b 行 a.b")
        let all = try literal.replace(in: input, at: nil, with: "")
        #expect(try all.applying(to: input) == "👍🏽开发开 发   ")
    }

    @Test func replacementDoesNotRescanOutputOrAcceptStaleInput() throws {
        let text = "aaaaa"
        let lookup = try MarkdownLookup(in: text, query: "aa", matchCase: true)
        #expect(lookup.hits.count == 2)
        let edit = try lookup.replace(in: text, at: nil, with: "aaa")
        #expect(try edit.applying(to: text) == "aaaaaaa")
        #expect(throws: Problem.self) { try lookup.replace(in: "other", at: nil, with: "a") }
        #expect(throws: Problem.self) { try lookup.replace(in: text, at: -1, with: "a") }
        #expect(throws: Problem.self) { try lookup.replace(in: text, at: 2, with: "a") }
        let empty = try MarkdownLookup(in: text, query: "b", matchCase: true)
        #expect(throws: Problem.self) { try empty.replace(in: text, at: nil, with: "a") }
    }

    @Test func storageAndSearchLimitsAreAppliedBeforeEditing() throws {
        let text = String(repeating: "甲", count: Policy.maxNote)
        let excess = String(repeating: "b", count: Policy.maxQuery + 1)
        let lookup = try MarkdownLookup(in: text, query: "甲", matchCase: false)
        #expect(lookup.hits.count == Policy.maxNote)
        #expect(throws: Problem.self) { try lookup.replace(in: text, at: nil, with: "甲乙") }
        #expect(throws: Problem.self) { try MarkdownFormat.section.edit(in: text, selection: full(text)) }
        #expect(throws: Problem.self) { try MarkdownPolicy.validate("a\0b") }
        #expect(throws: Problem.self) { try MarkdownLookup(in: text, query: "", matchCase: false) }
        for invalid in ["\n", "\0", excess, String(repeating: "\u{301}", count: MarkdownPolicy.fieldBytes)] {
            #expect(throws: Problem.self) { try MarkdownLookup(in: text, query: invalid, matchCase: false) }
            #expect(throws: Problem.self) { try lookup.replace(in: text, at: 0, with: invalid) }
        }
    }
}
