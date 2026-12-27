import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct MaterialReviewDiffTests {
    func diff(_ before: String, _ after: String, keep: Bool = false) throws -> MaterialReviewDiff {
        let f = try LocationFixture()
        defer { f.clean() }
        let old = f.entry(before), new = f.entry(after)
        var budget = MaterialReviewPolicy.batchBytes
        let row = MaterialReviewJournal.Record(key: Data(), version: try MaterialVersion(old, remaining: &budget),
                                               date: Date(), text: keep ? before : nil)
        let current = Entry(library: new.library, mode: keep ? .local : .readOnly, doc: new.doc)
        return MaterialReviewDiff(before: row, current: try MaterialVersion(new, remaining: &budget), entry: current)
    }

    @Test func boundedExactChanges() throws {
        let basic = try diff("上下文\n一\n二\n尾行", "上下文\n三\n尾行")
        #expect(basic.bodyChanged && basic.detailed && !basic.sourcesChanged && !basic.titleChanged)
        #expect(basic.removed.map(\.number) == [2, 3])
        #expect(basic.removed.compactMap(\.text).isEmpty)
        #expect(basic.inserted.map(\.text) == ["三"])
        let personal = try diff("甲\n乙", "乙\n甲", keep: true)
        #expect(personal.removed.count == 1 && personal.removed.first?.text == personal.inserted.first?.text)
        let unicode = try diff("é", "e\u{301}", keep: true)
        #expect(unicode.removed.count == 1 && unicode.inserted.count == 1)
        let summary = try diff(String(repeating: "a\n", count: MaterialReviewPolicy.maxLines), "新")
        #expect(summary.bodyChanged && !summary.detailed && summary.removed.isEmpty)
    }

    @Test func requiredDiskReadRejectsMissingSource() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        #expect(throws: Problem.self) { try MaterialReviewSession.verifyDisk(f.entry("只存在于快照")) }
    }
}

extension MaterialReviewDiffTests {
    @Test func titleAndAttachmentChangesAndRejectedWorkStillCounts() throws {
        let f = try LocationFixture()
        defer { f.clean() }
        let source = f.entry("不改正文")
        var doc = source.doc
        var remaining = MaterialReviewPolicy.documentBytes
        let version = try MaterialVersion(source, remaining: &remaining)
        let baseline = MaterialReviewJournal.Record(key: Data(), version: version, date: Date(), text: nil)
        doc.title = "新标题"
        doc.sources = [Source(name: "原件", digest: "a", segments: [.init(locator: "1", text: "甲")])]
        let updated = Entry(library: source.library, mode: source.mode, doc: doc)
        let changed = try MaterialVersion(updated, remaining: &remaining)
        let diff = MaterialReviewDiff(before: baseline, current: changed, entry: updated)
        #expect(diff.sourcesChanged && diff.titleChanged && !diff.bodyChanged)
        var limited = 150
        #expect(throws: Problem.self) { try MaterialVersion(updated, remaining: &limited) }
        #expect(limited < 150 && limited >= 0)
    }
}

extension MaterialReviewDiffTests {
    @Test func mixedLineEndingsAndBlankLines() throws {
        let result = try diff("前\r\n\r中\r后\n", "前\n\n改\r\n后\n", keep: true)
        #expect(result.removed.map(\.number) == [3])
        #expect(result.removed.map(\.text) == ["中"])
        #expect(result.inserted.map(\.text) == ["改"])
        let separators = try diff("标题\r\n正文", "标题\n正文")
        #expect(separators.bodyChanged && !separators.detailed)
    }
}
