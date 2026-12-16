import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("Markdown 表格草稿与单次编辑")
struct MarkdownTableDraftTests {
    private typealias Draft = MarkdownTableDraft
    private typealias Table = MarkdownTable
    private typealias Limits = MarkdownTablePolicy

    private enum Sample {
        static let unicode = "𠮷👍🏽e\u{301}"
        static let prefix = unicode + "\r\n\r\n"
        static let suffix = "\r\n\r\n后文"
        static let body = "  |  名称|  数量 |\r\n | :---- | ----: |\n |  e\u{301}\\q |  旧格  |  "
        static let source = prefix + body + suffix
        static let single = "| 类别 |\n| --- |"
        static let literal = #"a\|b|尾\"#
        static let fence = String(repeating: MarkdownFormat.code.rawValue, count: 3)
        static let symbols = ["", "A", "春", unicode, "|", "||", literal, #"a\b\\"#, "------", ":---:",
                              "1. 小节", "> 引用", "# 标题", "**强调**", "~~~", "甲  乙", "[[索引]]", "0"]
        static let endings = ["\n", "\r\n", "\r"]
        static let invalidCell = String(repeating: "字", count: Limits.maxCell + 1)
    }
    private typealias S = Sample

    @Test("新建和已有表格仅在有未应用修改或输入无效时确认取消，改回原状可直接关闭")
    func discardConfirmation() throws {
        for text in ["", S.source] {
            let table = try Table.parse(text).first
            let request = MarkdownTableRequest(revision: UUID(), source: text,
                                               selection: table?.range ?? .init(), table: table, cell: .first)
            let initial = Draft(table: table)
            var draft = initial
            #expect(!request.needsDiscardConfirmation(draft, hasInvalidInput: false))
            #expect(request.needsDiscardConfirmation(draft, hasInvalidInput: true))
            draft.alignments[0] = .center
            #expect(request.needsDiscardConfirmation(draft, hasInvalidInput: false))
            draft.alignments = initial.alignments
            try draft.insertRow(after: 0)
            #expect(request.needsDiscardConfirmation(draft, hasInvalidInput: false))
            try draft.removeRow(at: 1)
            #expect(!request.needsDiscardConfirmation(draft, hasInvalidInput: false))
            try draft.pasteTSV("新标题\t新值", row: 0, column: 0)
            #expect(request.needsDiscardConfirmation(draft, hasInvalidInput: false))
            draft.rows = initial.rows
            #expect(!request.needsDiscardConfirmation(draft, hasInvalidInput: false))
            if let table {
                draft.rows[1][0] = initial.rows[1][0].precomposedStringWithCanonicalMapping
                #expect(request.needsDiscardConfirmation(draft, hasInvalidInput: false))
                let updated = try applying(draft, in: text, at: table.range, replacing: table)
                #expect(!updated.utf8.elementsEqual(text.utf8))
            }
        }
    }

    private func only(_ text: String) throws -> Table {
        let tables = try Table.parse(text)
        #expect(tables.count == 1)
        return try #require(tables.first)
    }

    private func applying(_ draft: Draft, in text: String = "", at range: NSRange = .init(),
                          replacing table: Table? = nil) throws -> String {
        let proposed = try draft.edit(in: text, selection: range, replacing: table)
        let edit = try #require(proposed)
        #expect(edit.range == range)
        #expect(edit.selection.length == .zero)
        return try edit.applying(to: text)
    }

    @Test("默认表格含表头和两行空数据，增删行列时保持数据和对齐关系")
    func structure() throws {
        let initial = Draft()
        #expect(initial.rows == [["列 1", "列 2", "列 3"], ["", "", ""], ["", "", ""]])
        #expect(initial.alignments == [.natural, .natural, .natural])
        let original = Draft(table: try only(S.source))
        var draft = original
        try draft.insertRow(after: 0)
        #expect(draft.rows[1] == ["", ""])
        #expect(draft.rows[2] == original.rows[1])
        try draft.insertColumn(after: 0)
        #expect(draft.alignments == [.left, .natural, .right])
        #expect(draft.rows[2] == [original.rows[1][0], "", "旧格"])
        #expect(draft.rows.allSatisfy { $0.count == draft.alignments.count })
        try draft.removeRow(at: 1)
        try draft.removeColumn(at: 1)
        #expect(draft == original)
        try draft.removeRow(at: 1)
        try draft.removeColumn(at: 0)
        #expect(draft.rows == [["数量"]])
        #expect(draft.alignments == [.right])
        let minimum = draft
        #expect(throws: Problem.self) { try draft.removeColumn(at: 0) }
        #expect(throws: Problem.self) { try draft.removeRow(at: 0) }
        #expect(draft == minimum)
        #expect(try Draft(table: only(applying(draft))) == minimum)
    }

    @Test("索引越界、整数极值及超过行列上限均不得部分修改")
    func limits() throws {
        var draft = Draft()
        let base = draft
        for index in [Int.min, -1, base.rows.count, Int.max] {
            #expect(throws: Problem.self) { try draft.insertRow(after: index) }
            #expect(throws: Problem.self) { try draft.removeRow(at: index) }
            #expect(throws: Problem.self) { try draft.insertColumn(after: index) }
            #expect(throws: Problem.self) { try draft.removeColumn(at: index) }
            #expect(throws: Problem.self) { try draft.pasteTSV("甲", row: index, column: 0) }
            #expect(throws: Problem.self) { try draft.pasteTSV("甲", row: 0, column: index) }
            #expect(draft == base)
        }
        for _ in draft.rows.count..<Limits.maxRows { try draft.insertRow(after: 0) }
        for _ in draft.alignments.count..<Limits.maxColumns { try draft.insertColumn(after: 0) }
        draft.rows[Limits.maxRows - 1][Limits.maxColumns - 1] = String(repeating: "字", count: Limits.maxCell)
        let full = draft
        #expect(throws: Problem.self) { try draft.insertRow(after: 0) }
        #expect(throws: Problem.self) { try draft.insertColumn(after: 0) }
        #expect(draft == full)
        #expect(try Draft(table: only(applying(draft))) == full)
    }

    @Test("TSV 从指定格扩展行列，保留空字段并仅略去末尾一次换行")
    func paste() throws {
        var draft = Draft()
        draft.rows[1][1] = "原值"
        try draft.pasteTSV(" 甲 \t乙\r\n丙\t丁\r\n", row: 2, column: 2)
        #expect(draft.rows.count == 4)
        #expect(draft.alignments.count == 4)
        #expect(draft.rows[1] == ["", "原值", "", ""])
        #expect(draft.rows[2] == ["", "", "甲", "乙"])
        #expect(draft.rows[3] == ["", "", "丙", "丁"])
        var small = Draft(table: try only(S.single))
        try small.pasteTSV("\t右\n左\t\n", row: 0, column: 0)
        #expect(small.rows == [["", "右"], ["左", ""]])
        try small.pasteTSV("头\r值\r\r", row: 0, column: 0)
        #expect(small.rows == [["头", "右"], ["值", ""], ["", ""]])
        #expect(try Draft(table: only(applying(small))) == small)
    }

    @Test("TSV 中途遇到坏行、超长单元格或超出剩余行列时回滚整个草稿")
    func rejectedPaste() throws {
        let original = Draft()
        var draft = original
        let wide = Array(repeating: "值", count: Limits.maxColumns).joined(separator: "\t")
        let tall = Array(repeating: "值", count: Limits.maxRows).joined(separator: "\n")
        for value in ["", "甲\t乙\t丙\n丁\t戊", "甲\t乙\n丙\t" + S.invalidCell,
                      "甲\n乙\u{0}", wide, tall, String(repeating: "字", count: Policy.maxNote + 1)] {
            #expect(throws: Problem.self) { try draft.pasteTSV(value, row: 1, column: 1) }
            #expect(draft == original)
        }
    }

    @Test("在空文档和正文中插入表格时留出空行，转义后的每个字符均可读回")
    func insertion() throws {
        var draft = Draft()
        draft.rows[1] = [S.literal, S.unicode, "  多  空格  "]
        draft.alignments = [.left, .center, .right]
        for gap in ["", "\n", "\n\n"] {
            let left = S.unicode + gap
            let text = left + gap + "后文"
            let range = NSRange(location: left.utf16.count, length: .zero)
            let updated = try applying(draft, in: text, at: range)
            let saved = try only(updated)
            #expect((updated as NSString).substring(to: saved.range.location) == S.unicode + "\n\n")
            #expect((updated as NSString).substring(from: NSMaxRange(saved.range)) == "\n\n后文")
            #expect(saved.alignments == draft.alignments)
            #expect(saved.rows[1] == [S.literal, S.unicode, "多  空格"])
        }
        let empty = try applying(draft)
        #expect(try only(empty).range.location == .zero)
        #expect(empty.contains(Table.escape(S.literal)))
    }

    @Test("替换选中表格时仅改动指定格和对齐标记，未改动部分按原始字节保存")
    func preserveSource() throws {
        let original = try only(S.source)
        var draft = Draft(table: original)
        #expect(try draft.edit(in: S.source, selection: original.range, replacing: original) == nil)
        draft.rows[1][1] = "  旧格  "
        #expect(try draft.edit(in: S.source, selection: original.range, replacing: original) == nil)
        draft.rows[1][1] = "  新格  "
        let expected = S.source.replacingOccurrences(of: "旧格", with: "新格")
        let updated = try applying(draft, in: S.source, at: original.range, replacing: original)
        #expect(updated.utf8.elementsEqual(expected.utf8))
        draft.alignments[0] = .center
        let aligned = try applying(draft, in: S.source, at: original.range, replacing: original)
        let adjusted = expected.replacingOccurrences(of: ":----", with: ":---:")
        #expect(aligned.utf8.elementsEqual(adjusted.utf8))
    }

    @Test("无外围竖线时清空末格或写入标题语法，补齐边界后仍可读回原列数")
    func unborderedCells() throws {
        let source = "甲|乙\r\n---|:---:\r\n值|末格"
        let original = try only(source)
        for values in [["# 标题", "保留"], ["值", ""], ["", "末格"]] {
            var draft = Draft(table: original)
            draft.rows[1] = values
            let updated = try applying(draft, in: source, at: original.range, replacing: original)
            #expect(updated.hasPrefix("甲|乙\r\n---|:---:\r\n"))
            #expect(try Draft(table: only(updated)) == draft)
        }
    }

    @Test("结构变化后重新解析，保留前后正文及缩进，重复表格只替换选中的一张")
    func replaceOne() throws {
        let source = S.source + "\n\n" + S.body
        let tables = try Table.parse(source)
        try #require(tables.count == 2)
        let target = tables[1]
        var draft = Draft(table: target)
        try draft.insertColumn(after: 0)
        try draft.insertRow(after: 1)
        draft.rows[2] = [S.unicode, S.literal, "[[文档]]"]
        let updated = try applying(draft, in: source, at: target.range, replacing: target)
        #expect(updated.hasPrefix(S.source + "\n\n  |"))
        let saved = try Table.parse(updated)
        try #require(saved.count == 2)
        #expect(saved[0] == tables[0])
        #expect(Draft(table: saved[1]) == draft)
    }

    @Test("拒绝过期表格、选区错位、拆开字符、代码围栏和超长正文")
    func placement() throws {
        let table = try only(S.source)
        let stale = S.source.replacingOccurrences(of: "旧格", with: "异格")
        var draft = Draft(table: table)
        draft.rows[1][1] = "改动"
        let caret = NSRange(location: table.range.location, length: .zero)
        #expect(throws: Problem.self) { try draft.edit(in: stale, selection: table.range, replacing: table) }
        #expect(throws: Problem.self) { try draft.edit(in: S.source, selection: caret, replacing: table) }
        #expect(throws: Problem.self) { try draft.edit(in: S.source, selection: table.range, replacing: nil) }
        #expect(throws: Problem.self) { try draft.edit(in: S.source, selection: caret, replacing: nil) }
        let fenced = S.fence + "\n\n" + S.fence
        let full = String(repeating: "甲", count: Policy.maxNote)
        for (text, index) in [(S.unicode, 1), ("\r\n", 1), ("", NSNotFound), ("", -1),
                              (fenced, S.fence.utf16.count + 1), (full, full.utf16.count)] {
            let range = NSRange(location: index, length: .zero)
            #expect(throws: Problem.self) { try draft.edit(in: text, selection: range, replacing: nil) }
        }
    }

    @Test("写入前校验所有单元格和表格形状，拒绝换行、控制符和手工构造的残缺草稿")
    func invalidContent() throws {
        for value in ["\t", "\n", "\r\n", "\u{2028}", "\u{0}", S.invalidCell] {
            var draft = Draft()
            draft.rows[1][1] = value
            #expect(throws: Problem.self) { try draft.edit(in: "", selection: .init(), replacing: nil) }
        }
        var empty = Draft(), uneven = Draft(), unaligned = Draft(), oversized = Draft()
        empty.rows.removeAll()
        uneven.rows[1].removeLast()
        unaligned.alignments.removeAll()
        oversized.rows = Array(repeating: oversized.rows[0], count: Limits.maxRows + 1)
        for malformed in [empty, uneven, unaligned, oversized] {
            var draft = malformed
            #expect(throws: Problem.self) { try draft.edit(in: "", selection: .init(), replacing: nil) }
            #expect(throws: Problem.self) { try draft.insertColumn(after: 0) }
            #expect(throws: Problem.self) { try draft.pasteTSV("新值", row: 0, column: 0) }
            #expect(draft == malformed)
        }
    }

    @Test("所有行列组合均可粘贴、写入、重读和修改末格，前后正文不变")
    func gridRoundTrip() throws {
        let choices = Table.Alignment.allCases
        for height in 1...Limits.maxRows {
            for width in 1...Limits.maxColumns {
                let newline = S.endings[(height + width) % S.endings.count]
                let prefix = S.unicode + newline + newline
                let suffix = newline + newline + S.unicode
                let values = (0..<height).map { row in
                    (0..<width).map { S.symbols[(row * width + $0 + height) % S.symbols.count] }
                }
                let tsv = values.map { $0.joined(separator: "\t") }.joined(separator: newline) + newline
                var draft = Draft(table: try only(S.single))
                try draft.pasteTSV(tsv, row: 0, column: 0)
                try #require(draft.rows == values)
                draft.alignments = (0..<width).map { choices[($0 + height) % choices.count] }
                let position = NSRange(location: prefix.utf16.count, length: .zero)
                let body = try applying(draft, in: prefix + suffix, at: position)
                let table = try #require(Table.parse(body).first)
                try #require(Draft(table: table) == draft)
                #expect(try draft.edit(in: body, selection: table.range, replacing: table) == nil)
                draft.rows[height - 1][width - 1] = #"乙|\新"#
                let result = try applying(draft, in: body, at: table.range, replacing: table)
                let saved = try Table.parse(result)
                try #require(saved.count == 1)
                #expect(Draft(table: saved.first) == draft)
                #expect(result.hasPrefix(prefix) && result.hasSuffix(suffix))
            }
        }
    }
}
