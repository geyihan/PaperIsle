import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("即时编辑回车续写")
struct MarkdownContinuationTests {
    private enum Sample {
        static let label = "整理资料", tail = "保留后文", intro = "开头"
        static let cluster = "𠮷e\u{301}\u{1F44D}\u{1F3FD}"
        static let lf = "\n", cr = "\r", crlf = "\r\n"
        static let endings = [lf, cr, crlf, "\u{2028}", "\u{2029}"]
        static let blank = "", indent = "\t  ", outer = "\t>  ", inner = outer + ">\t"
        static let digit = "9", one = 1
        static let bullet = MarkdownFormat.list.rawValue, check = MarkdownFormat.task.rawValue
        static let prefixes = [
            (bullet, bullet), ("\t*\t", "\t*\t"), ("  +  ", "  +  "),
            ("+ [x] ", "+ [ ] "),
            ("\t*  [X]\t", "\t*  [ ]\t"), (check, check),
            ("0. ", "1. "), ("009)  ", "010)  "), ("9.\t", "10.\t"),
            ("\t99) [X] ", "\t100) [ ] "), (outer, outer), (inner, inner),
            (outer + "1. ", outer + "2. "), (inner + "+ [x] ", inner + "+ [ ] ")
        ]
        static let empty = [bullet, "\t*\t", indent + "+ [X]  ", "- [ ]", "\t009)  ", outer]
        static let plain = [blank, label, "## 标题", "-内容", "1.2", "1)内容", "１. 内容", "-12. 内容",
                            ">内容", "---", "-* 内容", "*强调*", "[ ] 任务", "前文 - 列表", "- 内容\r\n"]
        static let tick = String(repeating: MarkdownFormat.code.rawValue, count: 3)
        static let tilde = "~~~~", short = "~~~", language = "swift"
        static let invalid = "空\u{0}字符"
    }
    private typealias S = Sample

    private func edit(_ text: String, at offset: Int? = nil) throws -> MarkdownEdit? {
        try MarkdownContinuation.edit(in: text, selection: .init(location: offset ?? text.utf16.count, length: .zero))
    }

    /// Every edit must be reversible by replacing just the inserted text.
    private func apply(_ input: String, at offset: Int? = nil) throws -> String {
        let candidate = try edit(input, at: offset)
        let change = try #require(candidate)
        let result = try change.applying(to: input)
        let inserted = NSRange(location: change.range.location, length: change.replacement.utf16.count)
        #expect(change.selection == NSRange(location: NSMaxRange(inserted), length: .zero))
        let previous = (input as NSString).substring(with: change.range)
        let reverted = (result as NSString).replacingCharacters(in: inserted, with: previous)
        #expect(reverted.utf8.elementsEqual(input.utf8))
        return result
    }

    @Test("保留缩进与分隔符，任务默认未勾选，有序号保留宽度和标点")
    func prefixes() throws {
        for (prefix, continued) in S.prefixes {
            let text = prefix + S.label
            #expect(try apply(text) == text + S.lf + continued)
        }
    }

    @Test("原任务及后半段字符保持原样，新行可被清单解析器识别")
    func splitTask() throws {
        let start = S.intro + S.crlf + S.indent + "* [X] " + S.cluster
        let input = start + S.tail + S.crlf + S.label
        let result = try apply(input, at: start.utf16.count)
        let expected = start + S.crlf + S.indent + "* [ ] " + S.tail + S.crlf + S.label
        #expect(result.utf8.elementsEqual(expected.utf8))
        let rows = try ChecklistParser.tasks(in: result)
        #expect(rows.map(\.checked) == [true, false])
        #expect(rows.map(\.text) == [S.cluster, S.tail])
    }

    @Test("行内优先使用本行换行符，最后一行沿用上一行，空项只清前缀")
    func lineEndings() throws {
        for ending in S.endings {
            let first = S.intro + S.lf + S.bullet + S.label
            let suffix = ending + S.tail
            let inserted = try apply(first + suffix, at: first.utf16.count)
            #expect(inserted == first + ending + S.bullet + suffix)
            let last = S.intro + ending + S.bullet + S.label
            #expect(try apply(last) == last + ending + S.bullet)
            let empty = S.intro + ending + S.check
            #expect(try apply(empty + suffix, at: empty.utf16.count) == S.intro + ending + suffix)
        }
        let mixed = S.intro + S.cr + S.bullet
        #expect(try edit(mixed + S.lf + S.tail, at: mixed.utf16.count) == nil)
    }

    @Test("再次回车退出空项，引用内嵌列表逐层退出")
    func exitEmpty() throws {
        for marker in S.empty {
            #expect(try apply(marker) == S.blank)
            #expect(try apply(S.intro + S.crlf + marker) == S.intro + S.crlf)
        }
        let original = S.inner + S.check + S.label
        let continued = try apply(original)
        let blank = original + S.lf
        #expect(continued == blank + S.inner + S.check)
        let quoted = try apply(continued)
        #expect(quoted == blank + S.inner)
        let outer = try apply(quoted)
        #expect(outer == blank + S.outer)
        #expect(try apply(outer) == blank)
    }

    @Test("围栏内不续写，短围栏、错误符号与带语言后缀的闭合行无效")
    func fencedCode() throws {
        let row = S.bullet + S.label
        let opening = S.indent + S.tilde + S.language
        let body = [opening, S.short, S.tick, S.tilde + S.language, row].joined(separator: S.crlf)
        #expect(try edit(body) == nil)
        let closed = body + S.crlf + S.indent + S.tilde + S.crlf + row
        #expect(try apply(closed) == closed + S.crlf + S.bullet)
        let start = S.outer + S.tick + S.language
        #expect(try edit(start) == nil)
        #expect(try edit([start, S.inner + S.tick, S.outer + row].joined(separator: S.lf)) == nil)
        #expect(try edit([start, S.outer + row, S.outer + S.tick].joined(separator: S.lf)) == nil)
        let outside = start + S.lf + row
        #expect(try apply(outside) == outside + S.lf + S.bullet)
    }

    @Test("正文、非空选区、前缀内部、越界及不完整字符交还原始换行处理")
    func invalidCaret() throws {
        for line in S.plain { #expect(try edit(line) == nil) }
        let input = S.check + S.cluster + S.crlf + S.tail
        let selected = (input as NSString).range(of: S.cluster)
        #expect(try MarkdownContinuation.edit(in: input, selection: selected) == nil)
        for position in Int.zero..<S.check.utf16.count { #expect(try edit(input, at: position) == nil) }
        for position in [-S.one, NSNotFound, input.utf16.count + S.one, NSMaxRange(selected) + S.one] {
            #expect(try edit(input, at: position) == nil)
        }
        var position = S.check.utf16.count
        for character in S.cluster {
            let end = position + String(character).utf16.count
            for inside in (position + S.one)..<end { #expect(try edit(input, at: inside) == nil) }
            position = end
        }
    }

    @Test("超长序号和进位越界回退，正文及编辑结果遵守存储上限")
    func limits() throws {
        for width in [LiveMarkdown.maxOrderedDigits, LiveMarkdown.maxOrderedDigits + S.one, Policy.maxQuery] {
            let line = String(repeating: S.digit, count: width) + ". " + S.label
            #expect(try edit(line) == nil)
        }
        let full = S.bullet + String(repeating: S.digit, count: Policy.maxNote - S.bullet.count)
        #expect(throws: Problem.self) { try edit(full) }
        #expect(throws: Problem.self) { try edit(full + S.digit) }
        #expect(throws: Problem.self) { try edit(S.invalid) }
        #expect(throws: Problem.self) { try edit(S.bullet + "\u{1F469}\u{200D}\u{1F4BB}") }
    }
}
