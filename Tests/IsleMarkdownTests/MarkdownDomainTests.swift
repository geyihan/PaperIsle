import Foundation
import IsleMarkdown
import Testing

/// No application target, view lifecycle or storage is needed for these contracts.
@Suite("Markdown 解析模块边界")
struct MarkdownDomainTests {
    private enum Sample {
        static let crlf = "\r\n", single = 1
        static let composed = "é", combining = "e\u{301}", supplementary = "𠀀"
        static let heading = "测试章节", label = "核对" + combining
        static let opening = "~~~swift", closing = "~~~"
        static let literal = "- [ ] 代码示例"
        static let item = "- [ ] " + label
        static let checked = "- [x] " + label
        static let link = "[资料](https://example.invalid)"
        static let table = ["| 编号 | 说明 |", "| :--- | ---: |", "| 甲 | **原样** \\| 保留 |"]
        static let cell = "**原样** | 保留"
        static let emphasis = "**" + supplementary + combining + "**"
        static let formula = "$x^2$"
        static let illegal = "\u{0}"
    }

    @Test("清单、编辑器和代码块共享源文本坐标，等价字形不能替代原文")
    func literalFencesAndExactToggle() throws {
        let section = String(repeating: MarkdownHeading.headingPrefix, count: MarkdownHeading.maxHeadingDepth)
        let heading = section + " " + Sample.heading
        let prefix = [heading, Sample.opening, Sample.literal, Sample.closing].joined(separator: Sample.crlf)
        let source = prefix + Sample.crlf + Sample.item
        let parsed = try LiveMarkdown(source)
        #expect(parsed.lines.map(\.block) == [.heading(MarkdownHeading.maxHeadingDepth), .fence,
                                               .code, .fence, .task(false)])
        let block = try #require(parsed.codeBlocks.first)
        #expect((source as NSString).substring(with: block.range)
                == [Sample.opening, Sample.literal, Sample.closing, ""].joined(separator: Sample.crlf))
        let list = try ChecklistParser.tasks(in: source)
        #expect(list.count == Sample.single)
        let task = try #require(list.first)
        #expect(task.heading == Sample.heading && task.text == Sample.label)
        let after = try task.toggled(in: source)
        #expect(after.utf8.elementsEqual((prefix + Sample.crlf + Sample.checked).utf8))
        #expect(ChecklistParser.isSingleToggle(from: source, to: after))
        let changed = source.precomposedStringWithCanonicalMapping
        #expect(source == changed && !source.utf8.elementsEqual(changed.utf8))
        #expect(throws: (any Error).self) { try task.toggled(in: changed) }
    }

    @Test("表格原文保持字面量，围栏内的同一张表不重复解析")
    func tableAndInlineProjection() throws {
        let source = ([Sample.opening] + Sample.table + [Sample.closing] + Sample.table +
                      ["", [Sample.emphasis, Sample.link, Sample.formula].joined(separator: " ")])
            .joined(separator: Sample.crlf)
        let parsed = try LiveMarkdown(source)
        #expect(parsed.tables.count == Sample.single)
        let table = try #require(parsed.tables.first)
        #expect(table.alignments == [.left, .right])
        #expect(table.rows.last?.last == Sample.cell)
        #expect((source as NSString).substring(with: table.range) == Sample.table.joined(separator: Sample.crlf))
        for line in parsed.lines where NSLocationInRange(line.range.location, table.range) {
            #expect(line.spans.isEmpty)
        }
        let last = try #require(parsed.lines.last)
        #expect(last.spans.map(\.style) == [.bold, .link, .formula])
        #expect(last.spans.map { (source as NSString).substring(with: $0.range) }
                == [Sample.emphasis, Sample.link, Sample.formula])
    }

    @Test("拒绝拆分字素、代理对和换行的范围，编辑结果再次校验选区")
    func graphemeBoundaries() throws {
        let partial = NSRange(location: Sample.single, length: .zero)
        let full = NSRange(location: .zero, length: Sample.composed.utf16.count)
        for replacement in [Sample.supplementary, Sample.combining, Sample.crlf] {
            #expect(throws: (any Error).self) { try MarkdownPolicy.check(partial, in: replacement) }
            let edit = MarkdownEdit(range: full, replacement: replacement, selection: partial)
            #expect(throws: (any Error).self) { try edit.applying(to: Sample.composed) }
        }
        #expect(throws: (any Error).self) { try LiveMarkdown(Sample.illegal) }
        #expect(throws: (any Error).self) {
            try MarkdownPolicy.check(NSRange(location: NSNotFound, length: Int.max), in: Sample.composed)
        }
    }
}
