import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("Markdown 表格解析与原文坐标")
struct MarkdownTableTests {
    private typealias Table = MarkdownTable
    private typealias Limits = MarkdownTablePolicy

    private enum Sample {
        static let unicode = "𠮷👍🏽e\u{301}"
        static let header = "| 客户 | 进度 |"
        static let divider = "| :--- | ---: |"
        static let row = "| 编校 | 已验收 |"
        static let line = "| 表头 |"
        static let single = "| --- |"
        static let crlf = "\r\n"
        static let table = [header, divider, row].joined(separator: crlf)
        static let pipe = "|", slash = "\\"
        static let indent = "    "
        static let fence = String(repeating: MarkdownFormat.code.rawValue, count: 3)
    }

    private typealias S = Sample

    private func only(_ source: String) throws -> Table {
        let tables = try Table.parse(source)
        #expect(tables.count == 1)
        let table = try #require(tables.first)
        try MarkdownPolicy.check(table.range, in: source)
        #expect(table.lineRanges.count == table.rows.count + 1)
        #expect(table.lineRanges.first?.location == table.range.location)
        #expect(table.rows.allSatisfy { $0.count == table.alignments.count })
        for range in table.lineRanges {
            try MarkdownPolicy.check(range, in: source)
            #expect(NSIntersectionRange(range, table.range) == range)
            let line = (source as NSString).substring(with: range)
            #expect(line.rangeOfCharacter(from: .newlines) == nil)
            let cells = try #require(Table.fields(in: line))
            #expect(cells.count == table.alignments.count)
            for cell in cells {
                try MarkdownPolicy.check(cell, in: line)
                try MarkdownPolicy.check(NSRange(location: range.location + cell.location, length: cell.length), in: source)
            }
        }
        return table
    }

    @Test("混合换行和非 BMP 前文不影响 UTF‑16 范围，末行换行留给正文")
    func sourceCoordinates() throws {
        let head = "  | " + S.unicode + " | 进度 |\t"
        let row = "\t" + S.unicode + "\t"
        let data = " |" + row + "| 已完成 |   "
        let body = head + S.crlf + S.divider + "\r" + data
        let prefix = S.unicode + "\n\n"
        let source = prefix + body + S.crlf + "后文"
        let table = try only(source)
        #expect(table.range == NSRange(location: prefix.utf16.count, length: body.utf16.count))
        #expect((source as NSString).substring(with: table.range).utf8.elementsEqual(body.utf8))
        #expect(table.lineRanges.map { (source as NSString).substring(with: $0) } == [head, S.divider, data])
        #expect(table.rows == [[S.unicode, "进度"], [S.unicode, "已完成"]])
        #expect(table.rows.first?.first?.utf8.elementsEqual(S.unicode.utf8) == true)
        #expect(table.alignments == [.left, .right])
        let fields = try #require(Table.fields(in: data))
        #expect(fields.first == (data as NSString).range(of: S.unicode))
    }

    @Test("外围竖线可省略或只写一侧，对齐与语法分隔行单独保存")
    func alignmentsAndBorders() throws {
        let plain = "自然 | 左 | 中 | 右\n---- | :--- | :-----: | ---:\n| A | B | C | D\n甲|乙|丙|丁|"
        let table = try only(plain)
        #expect(table.range.length == plain.utf16.count)
        #expect(table.alignments == [.natural, .left, .center, .right])
        #expect(table.rows == [["自然", "左", "中", "右"], ["A", "B", "C", "D"], ["甲", "乙", "丙", "丁"]])
        #expect(try only("   甲|乙\n   ---|---").rows == [["甲", "乙"]])
        #expect(try only(S.line + "\n" + S.single).rows == [["表头"]])
        #expect(try only("表头|\n| :---:\n内容|\n正文").rows == [["表头"], ["内容"]])
        for source in ["标题\n---", "标题\n|---|", "|标题|\n---", "甲\\|乙\n---|---", "|\n|---|"] {
            #expect(try Table.parse(source).isEmpty)
        }
    }

    @Test("空格保留内文间距，空单元格坐标停在右侧竖线前")
    func emptyFields() throws {
        let data = "  | \t || 中  间 |"
        let table = try only("||标题||\n|---|---|---|\n" + data)
        #expect(table.rows == [["", "标题", ""], ["", "", "中  间"]])
        let ranges = try #require(Table.fields(in: data))
        let gap = (data as NSString).range(of: "||")
        #expect(ranges == [NSRange(location: gap.location, length: .zero),
                           NSRange(location: gap.location + 1, length: .zero),
                           (data as NSString).range(of: "中  间")])
        #expect(try only("||\n|---|\n||").rows == [[""], [""]])
    }

    @Test("奇偶反斜线区分内容与分隔符，未知转义、代码和文档关联按原文保留")
    func escapesAndMarkup() throws {
        let code = MarkdownFormat.code.rawValue + "a|b" + MarkdownFormat.code.rawValue
        let values = [#"目录\子目录\"#, #"a|b\|c"#, #"\\server\folder"#, #"A\*B"#, "[[资料]]", code]
        let header = values.map(Table.escape).joined(separator: " | ")
        let divider = Array(repeating: "---", count: values.count).joined(separator: " | ")
        let source = header + "\n" + divider
        let table = try only(source)
        #expect(table.rows == [values])
        let ranges = try #require(Table.fields(in: header))
        #expect(ranges.map { (header as NSString).substring(with: $0) } == values.map(Table.escape))
        #expect(try WikiLinks.counts(in: source) == ["资料": 1])
        let data = #"a\\|b\|c|d\\\|e|C:\temp"#
        let odd = try only("首|次|再|末\n---|---|---|---\n" + data)
        #expect(odd.rows.last == [#"a\"#, "b|c", #"d\|e"#, #"C:\temp"#])
        for count in Int.zero...Limits.maxColumns {
            let value = String(repeating: S.slash, count: count) + S.pipe + S.unicode
            let raw = "| " + Table.escape(value) + " |"
            #expect(try only(S.line + "\n" + S.single + "\n" + raw).rows.last == [value])
        }
    }

    @Test("重复表格按原文位置区分，段落、标题和列表不会被吸收")
    func repeatedTables() throws {
        let between = "\n\n段落\n# 说明 | 章节\n\n"
        let source = S.table + between + S.table + "\n- [ ] 任务 | 标记"
        let tables = try Table.parse(source)
        #expect(tables.count == 2)
        let first = try #require(tables.first), second = try #require(tables.last)
        #expect(first != second && first.rows == second.rows && first.alignments == second.alignments)
        #expect(first.range.location == .zero && second.range.location == (S.table + between).utf16.count)
        #expect(tables.allSatisfy { (source as NSString).substring(with: $0.range) == S.table })
        #expect(try Table.parse(source) == tables)
    }

    @Test("围栏、缩进代码、引用、标题与 Markdown 列表不进入表格")
    func protectedBlocks() throws {
        for marker in [S.indent, "\t", "> ", ">> ", "> > ", "# ", "- ", "+ ", "* ", "- [ ] ", "007) ", "1. "] {
            let source = [S.header, S.divider, S.row].map { marker + $0 }.joined(separator: "\n")
            #expect(try Table.parse(source).isEmpty)
        }
        let fenced = ["  ~~~~md", S.table, "~~~", S.table, "~~~~swift", S.table, "~~~~",
                      S.fence, S.table, "> " + S.fence, S.table, S.fence, "", S.table]
        let source = fenced.joined(separator: "\n")
        let table = try only(source)
        #expect(NSMaxRange(table.range) == source.utf16.count)
        #expect(try Table.parse(S.fence + "md\n" + S.table).isEmpty)
        #expect(try only("> " + S.fence + "\n> 示例\n" + S.table).rows.last == ["编校", "已验收"])
    }

    @Test("分隔行或连续数据列数错误时整表留在原文，下一段仍能识别")
    func rejectsRaggedTables() throws {
        let prefix = S.header + "\n" + S.divider + "\n"
        let bad = ["|少一列|", "多|出|列", "|", "| " + String(repeating: "字", count: Limits.maxCell + 1) + " | 数据 |"]
        for malformed in bad {
            let rejected = prefix + S.row + "\n" + malformed + "\n" + S.row
            #expect(try Table.parse(rejected).isEmpty)
            let valid = try only(rejected + "\n\n" + S.table)
            #expect(valid.range.location == (rejected + "\n\n").utf16.count)
        }
        for divider in ["-- | ---", "--- | --- | ---", "|---|", "--- | :--:", "--- | :---::", "--- | - - -", "甲 | 乙"] {
            #expect(try Table.parse(S.header + "\n" + divider + "\n" + S.row).isEmpty)
        }
    }

    @Test("行数包含表头，列数及解码后字符数按上限校验")
    func dimensionsAndDecodedSize() throws {
        func sized(_ columns: Int) -> String {
            let header = Array(repeating: S.unicode, count: columns).joined(separator: "|")
            return header + "\n" + Array(repeating: "---", count: columns).joined(separator: "|")
        }
        #expect(try only(sized(Limits.maxColumns)).alignments.count == Limits.maxColumns)
        #expect(try Table.parse(sized(Limits.maxColumns + 1)).isEmpty)
        let full = ([S.header, S.divider] + Array(repeating: S.row, count: Limits.maxRows - 1)).joined(separator: "\n")
        #expect(try only(full).rows.count == Limits.maxRows)
        #expect(try Table.parse(full + "\n" + S.row).isEmpty)
        for symbol in ["e\u{301}", "𠮷", S.pipe, S.slash] {
            let cell = String(repeating: symbol, count: Limits.maxCell)
            let raw = "| " + Table.escape(cell) + " |\n" + S.single
            #expect(try only(raw).rows == [[cell]])
            #expect(try Table.parse("| " + Table.escape(cell + symbol) + " |\n" + S.single).isEmpty)
        }
    }

    @Test("空文档、超长或非法输入、大量竖线、非法单行与取消")
    func boundsAndCancellation() async throws {
        #expect(try Table.parse("").isEmpty)
        #expect(try Table.parse(String(repeating: S.pipe, count: Policy.maxNote)).isEmpty)
        #expect(throws: Problem.self) { try Table.parse(String(repeating: S.pipe, count: Policy.maxNote + 1)) }
        #expect(throws: Problem.self) { try Table.parse(S.table + "\u{0}") }
        for line in ["", "无竖线", S.header + "\r", S.header + "\n", S.header + "\u{0B}",
                     "\t" + S.header, S.fence + S.header, "\u{0}|"] {
            #expect(Table.fields(in: line) == nil)
        }
        let job = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Table.parse(S.table)
        }
        await #expect(throws: CancellationError.self) { try await job.value }
    }
}
