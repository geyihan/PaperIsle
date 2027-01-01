import Foundation
import IsleCore
import IsleMarkdown

struct MarkdownTableDraft: Equatable, Sendable {
    private typealias Limits = MarkdownTablePolicy
    private enum Format {
        static let columns = 3, rows = 3, header = 0, separator = 1, breaks = 2
        static let pipe = String(Limits.pipe), gap = String(Limits.space), tab: Character = "\t"
        static let spaces = CharacterSet(charactersIn: gap)
        static let rule = String(repeating: String(Limits.dash), count: Limits.minDashes)
        static let align = String(Limits.colon)
        static let dimensions = Problem("表格须有 1 至 \(Limits.maxColumns) 列、1 至 \(Limits.maxRows) 行（含表头），每行列数相同。")
        static let position = Problem("行列位置无效，表头和最后一列不能删除。")
        static let cell = Problem("每格最多 \(Limits.maxCell) 字，不能包含换行、制表符或控制字符。")
        static let paste = Problem("粘贴内容为空、超限或每行列数不一致。请使用制表符分列。")
        static let placement = Problem("此处无法完整保留表格，请将光标移至普通正文或在源码中编辑。")
        static func title(_ column: Int) -> String { "列 \(column + 1)" }
    }

    var rows: [[String]]
    var alignments: [MarkdownTable.Alignment]

    init(table: MarkdownTable? = nil) {
        if let table {
            rows = table.rows
            alignments = table.alignments
        } else {
            alignments = Array(repeating: .natural, count: Format.columns)
            rows = Array(repeating: Array(repeating: "", count: Format.columns), count: Format.rows)
            rows[Format.header] = alignments.indices.map(Format.title)
        }
    }

    // Saving preserves the original spelling of Unicode text. Cancelling must
    // also notice an edit between canonically equivalent character sequences.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.alignments == rhs.alignments && sameCells(lhs.rows, rhs.rows)
    }

    private static func sameCells(_ lhs: [[String]], _ rhs: [[String]]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (left, right) in zip(lhs, rhs) {
            guard left.count == right.count,
                  zip(left, right).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { return false }
        }
        return true
    }

    private func checkShape() throws {
        guard !rows.isEmpty, rows.count <= Limits.maxRows, !alignments.isEmpty, alignments.count <= Limits.maxColumns,
              rows.allSatisfy({ $0.count == alignments.count }) else { throw Format.dimensions }
    }

    mutating func insertRow(after index: Int) throws {
        try checkShape()
        guard rows.indices.contains(index), rows.count < Limits.maxRows else { throw Format.dimensions }
        rows.insert(Array(repeating: "", count: alignments.count), at: index + 1)
    }

    mutating func insertColumn(after index: Int) throws {
        try checkShape()
        guard alignments.indices.contains(index), alignments.count < Limits.maxColumns else { throw Format.dimensions }
        alignments.insert(.natural, at: index + 1)
        for row in rows.indices {
            rows[row].insert(row == Format.header ? Format.title(index + 1) : "", at: index + 1)
        }
    }

    mutating func removeRow(at index: Int) throws {
        try checkShape()
        guard rows.indices.contains(index), index != Format.header else { throw Format.position }
        rows.remove(at: index)
    }

    mutating func removeColumn(at index: Int) throws {
        try checkShape()
        guard alignments.count > 1, alignments.indices.contains(index) else { throw Format.position }
        for indexOfRow in rows.indices { rows[indexOfRow].remove(at: index) }
        alignments.remove(at: index)
    }

    private static func checked(_ cell: String) throws -> String {
        guard Limits.accepts(cell) else { throw Format.cell }
        return cell.trimmingCharacters(in: Format.spaces)
    }

    mutating func pasteTSV(_ value: String, row: Int, column: Int) throws {
        try checkShape()
        guard rows.indices.contains(row), alignments.indices.contains(column),
              !value.isEmpty, value.utf8.count <= Policy.maxRecord, value.count <= Policy.maxNote else { throw Format.paste }
        try MarkdownPolicy.validate(value)
        var lines = value.split(maxSplits: Limits.maxRows, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true { lines.removeLast() }
        guard !lines.isEmpty, lines.count <= Limits.maxRows - row else { throw Format.paste }
        var copy = self
        var width: Int?
        for (offset, line) in lines.enumerated() {
            let fields = line.split(separator: Format.tab, maxSplits: Limits.maxColumns, omittingEmptySubsequences: false)
            guard !fields.isEmpty, fields.count <= Limits.maxColumns - column,
                  width == nil || fields.count == width else { throw Format.paste }
            width = fields.count
            while copy.alignments.count < column + fields.count { try copy.insertColumn(after: copy.alignments.count - 1) }
            if copy.rows.count <= row + offset { try copy.insertRow(after: copy.rows.count - 1) }
            for (index, field) in fields.enumerated() {
                copy.rows[row + offset][column + index] = try Self.checked(String(field))
            }
        }
        self = copy
    }

    private func delimiter(_ alignment: MarkdownTable.Alignment) -> String {
        switch alignment {
        case .natural: Format.rule
        case .left: Format.align + Format.rule
        case .center: Format.align + Format.rule + Format.align
        case .right: Format.rule + Format.align
        }
    }

    /// Preserve the original padding, unedited cell spellings and even mixed
    /// line endings when updating a table with the same dimensions.
    private func encoded(_ cells: [[String]], source: NSString, table: MarkdownTable?, newline: String) throws -> String {
        var lines = cells.map { $0.map(MarkdownTable.escape) }
        lines.insert(alignments.map(delimiter), at: Format.separator)
        let gutter = Format.gap + Format.pipe + Format.gap
        var indentation = ""
        if let table {
            indentation = String(source.substring(with: table.lineRanges[Format.header]).prefix { $0 == Limits.space })
        }
        func standard(_ values: [String]) -> String {
            indentation + Format.pipe + Format.gap + values.joined(separator: gutter) + Format.gap + Format.pipe
        }
        guard let table, table.rows.count == rows.count, table.alignments.count == alignments.count else {
            return lines.map(standard).joined(separator: newline)
        }
        var output = ""
        for (index, range) in table.lineRanges.enumerated() {
            if index > .zero {
                let prior = NSMaxRange(table.lineRanges[index - 1])
                output += source.substring(with: NSRange(prior..<range.location))
            }
            let original = source.substring(with: range)
            guard let fields = MarkdownTable.fields(in: original), fields.count == alignments.count
            else { throw Format.placement }
            let changed = NSMutableString(string: original)
            for column in fields.indices.reversed() {
                if index == Format.separator {
                    if table.alignments[column] == alignments[column] { continue }
                } else {
                    let row = index > Format.separator ? index - 1 : index
                    if table.rows[row][column].utf8.elementsEqual(cells[row][column].utf8) { continue }
                }
                changed.replaceCharacters(in: fields[column], with: lines[index][column])
            }
            // The last bare cell may become empty, or the new first cell may
            // look like a heading. Add outer pipes only when needed.
            let result = changed as String
            output += MarkdownTable.fields(in: result)?.count == fields.count ? result : standard(lines[index])
        }
        return output
    }

    private func lineBreak(in body: NSString, at location: Int) -> String {
        var start = Int.zero, end = Int.zero, contents = Int.zero
        body.getLineStart(&start, end: &end, contentsEnd: &contents, for: NSRange(location: location, length: .zero))
        if contents == end, start > .zero {
            body.getLineStart(nil, end: &end, contentsEnd: &contents, for: NSRange(location: start - 1, length: .zero))
        }
        return contents < end ? body.substring(with: NSRange(contents..<end)) : ReadingPolicy.separator
    }

    func edit(in text: String, selection: NSRange, replacing table: MarkdownTable?) throws -> MarkdownEdit? {
        try checkShape()
        try MarkdownPolicy.validate(text)
        try MarkdownPolicy.check(selection, in: text)
        let body = text as NSString
        let originals = try MarkdownTable.parse(text)
        if let table {
            guard selection == table.range, originals.contains(table) else { throw MarkdownPolicy.stale }
        } else {
            guard selection.length == .zero, !originals.contains(where: {
                selection.location >= $0.range.location && selection.location <= NSMaxRange($0.range)
            }) else { throw Format.placement }
        }
        let cells = try rows.map { try $0.map(Self.checked) }
        let newline = lineBreak(in: body, at: selection.location)
        let encoded = try encoded(cells, source: body, table: table, newline: newline)
        var prefix = "", suffix = ""
        var offset = selection.location + encoded.utf16.count
        if table == nil {
            let before = body.substring(to: selection.location), after = body.substring(from: selection.location)
            let left = before.reversed().prefix(Format.breaks).prefix(while: \.isNewline).count
            let right = after.prefix(Format.breaks).prefix(while: \.isNewline).count
            if !before.isEmpty { prefix = String(repeating: newline, count: Format.breaks - left) }
            suffix = String(repeating: newline, count: Format.breaks - right)
            offset += prefix.utf16.count + suffix.utf16.count
            if suffix.isEmpty { offset += after.prefix(1).utf16.count }
        } else if NSMaxRange(selection) < body.length {
            offset += body.substring(from: NSMaxRange(selection)).prefix(1).utf16.count
        }
        let replacement = prefix + encoded + suffix
        guard !body.substring(with: selection).utf8.elementsEqual(replacement.utf8) else { return nil }
        let change = MarkdownEdit(range: selection, replacement: replacement, selection: .init(location: offset, length: .zero))
        let updated = try change.applying(to: text)
        let tables = try MarkdownTable.parse(updated)
        let range = NSRange(location: selection.location + prefix.utf16.count, length: encoded.utf16.count)
        guard tables.count == originals.count + (table == nil ? 1 : 0),
              let saved = tables.first(where: { $0.range == range }),
              saved.alignments == alignments, Self.sameCells(saved.rows, cells) else { throw Format.placement }
        return change
    }
}
