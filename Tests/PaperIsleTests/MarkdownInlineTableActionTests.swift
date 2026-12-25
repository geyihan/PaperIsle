import Foundation
import Testing
@testable import PaperIsle

struct MarkdownInlineTableActionTests {
    private let sample = """
    | A | B |
    | --- | --- |
    | 1 | 2 |
    | 3 | 4 |
    """

    private func apply(
        _ action: MarkdownInlineTableAction,
        to source: String,
        at cell: MarkdownCell
    ) throws -> (String, [[String]]) {
        let table = try #require(try MarkdownTable.parse(source).first)
        let edit = try #require(try action.edit(in: source, table: table, at: cell))
        let updated = try edit.applying(to: source)
        let reparsed = try #require(try MarkdownTable.parse(updated).first)
        return (updated, reparsed.rows)
    }

    @Test func replaceEscapesPipeAndRetainsProseAndCRLF() throws {
        let source = "Before\r\n\r\n| A | B |\r\n| --- | --- |\r\n| 1 | 2 |\r\n\r\nAfter\r\n"
        let (updated, rows) = try apply(.replace("x|y"), to: source, at: MarkdownCell(row: 1, column: 1))
        #expect(updated.hasPrefix("Before\r\n\r\n"))
        #expect(updated.hasSuffix("\r\n\r\nAfter\r\n"))
        #expect(updated.contains("x\\|y"))
        #expect(!updated.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        #expect(rows == [["A", "B"], ["1", "x|y"]])
    }

    @Test func replaceWithUnchangedValueReturnsNil() throws {
        let table = try #require(try MarkdownTable.parse(sample).first)
        let edit = try MarkdownInlineTableAction.replace("2")
            .edit(in: sample, table: table, at: MarkdownCell(row: 1, column: 1))
        #expect(edit == nil)
    }

    @Test func insertAndRemoveRowPreserveOtherRows() throws {
        let (inserted, insertedRows) = try apply(.insertRow, to: sample, at: MarkdownCell(row: 1, column: 0))
        #expect(insertedRows == [["A", "B"], ["1", "2"], ["", ""], ["3", "4"]])
        let (_, removedRows) = try apply(.removeRow, to: inserted, at: MarkdownCell(row: 1, column: 1))
        #expect(removedRows == [["A", "B"], ["", ""], ["3", "4"]])
    }

    @Test func insertAndRemoveColumnPreserveOtherColumns() throws {
        let (inserted, insertedRows) = try apply(.insertColumn, to: sample, at: MarkdownCell(row: 1, column: 0))
        #expect(insertedRows == [["A", "列 2", "B"], ["1", "", "2"], ["3", "", "4"]])
        let (_, removedRows) = try apply(.removeColumn, to: inserted, at: MarkdownCell(row: 1, column: 0))
        #expect(removedRows == [["列 2", "B"], ["", "2"], ["", "4"]])
    }

    @Test func rejectsInvalidIndicesHeaderDeleteOnlyColumnAndNewlines() throws {
        let table = try #require(try MarkdownTable.parse(sample).first)
        let invalidCells = [
            MarkdownCell(row: -1, column: 0),
            MarkdownCell(row: 3, column: 0),
            MarkdownCell(row: 1, column: -1),
            MarkdownCell(row: 1, column: 2),
        ]
        for cell in invalidCells {
            #expect(throws: (any Error).self) {
                _ = try MarkdownInlineTableAction.replace("z").edit(in: sample, table: table, at: cell)
            }
        }
        #expect(throws: (any Error).self) {
            _ = try MarkdownInlineTableAction.removeRow.edit(in: sample, table: table, at: MarkdownCell(row: 0, column: 0))
        }
        let singleCol = "| Only |\n| --- |\n| 1 |\n"
        let singleTable = try #require(try MarkdownTable.parse(singleCol).first)
        #expect(throws: (any Error).self) {
            _ = try MarkdownInlineTableAction.removeColumn.edit(in: singleCol, table: singleTable, at: MarkdownCell(row: 1, column: 0))
        }
        for badValue in ["a\nb", "a\r\nb"] {
            #expect(throws: (any Error).self) {
                _ = try MarkdownInlineTableAction.replace(badValue).edit(in: sample, table: table, at: MarkdownCell(row: 1, column: 0))
            }
        }
    }
}
