import Foundation
import Testing
@testable import PaperIsle

@Suite("归档升级与回退")
struct ReportUpgradeTests {
    @Test func forkRejectsSwappedDirectory() throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let moved = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        defer {
            try? manager.removeItem(at: home)
            try? manager.removeItem(at: moved)
        }
        let source = try LocalArchiveFile<ReportPolicy>(home: home, record: UUID())
        let bytes = Data("original".utf8)
        try source.publish(bytes, replacing: nil)
        try source.exclusively {
            try manager.moveItem(at: home, to: moved)
            try manager.createDirectory(at: home, withIntermediateDirectories: false)
            #expect(throws: (any Error).self) {
                try source.forkLocked(Data("copy".utf8), record: UUID(), baseline: bytes)
            }
        }
        #expect(try manager.contentsOfDirectory(atPath: home.path).isEmpty)
        #expect(try manager.contentsOfDirectory(atPath: moved.path).count == 1)
        #expect(try source.read() == bytes)
    }

    @Test func hiddenDayNotesAreNotDiffedOrCopiedFromHistory() throws {
        let date = PlanPolicy.calendar.startOfDay(for: .now)
        let context = ReportContext(kind: .day, date: date, filter: .init())
        let source = ReportSourceStamp(plan: ReportSourceStamp.digest(nil))
        var day = WorkDayDraft(date: date)
        day.options.includeUpcoming = false
        day.options.upcomingNote = "隐藏补充"
        let past = ReportEntry(context: context, source: source, content: .daily(day))
        day.options.upcomingNote = ""
        day.derivedSummary = true
        day.summary = "自动生成"
        let current = ReportEntry(context: context, source: source, content: .daily(day))
        #expect(past.compared(to: current).identical)
        var journal = try ReportJournal(id: UUID(), current: current)
        journal.history = [past]
        #expect(journal.latestManual == "隐藏补充")
        #expect(try journal.current.rechecked(plan: ReportSourceStamp.digest(Data([1]))).manual.isEmpty)
    }

    @Test func naturalPeriodCheckpoints() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = ReportArchive(home: home)
        let cal = PlanPolicy.calendar
        let first = try #require(cal.date(from: DateComponents(year: 2024, month: 4, day: 1)))
        let wrong = try #require(cal.date(byAdding: .day, value: 1, to: first))
        let digest = ReportSourceStamp.digest(nil)
        for kind in [ReportContext.Kind.month, .quarter, .retrospective] {
            let scope = ReportContext(kind: kind, date: first, filter: .init())
            var entry = ReportEntry(context: scope, source: .init(plan: digest),
                                    content: .period(.init(summary: "总结", highlights: [UUID()])))
            let base = try archive.save(entry, id: UUID(), expected: nil, checkpoint: false)
            entry.id = UUID()
            entry.content = .period(.init(summary: "修订", highlights: []))
            let result = try archive.save(entry, id: base.id, expected: base.revision, checkpoint: true)
            let saved = try archive.read(result.id)
            #expect(saved.schema == ReportPolicy.schema)
            #expect(saved.history.first?.content == base.current.content)
            #expect(saved.current.content == entry.content)
            let alternate = ReportContext(kind: kind, date: wrong, filter: .init())
            #expect(throws: (any Error).self) { try alternate.validate() }
            let linked = ReportEntry(context: scope, source: .init(plan: digest, links: digest), content: entry.content)
            #expect(throws: (any Error).self) { try linked.validate() }
        }
    }

    @Test func recheckOnlyIndependentInput() throws {
        let date = PlanPolicy.calendar.startOfDay(for: .now)
        let old = ReportSourceStamp.digest(nil), fresh = ReportSourceStamp.digest(Data([1]))
        let context = ReportContext(kind: .day, date: date, filter: .init())
        var draft = WorkDayDraft(date: date, summary: "写作生成", derivedSummary: true)
        draft.options.upcomingNote = "补充"
        let entry = ReportEntry(context: context, source: .init(plan: old), content: .daily(draft),
                                composition: "被替换稿", snapshot: "预览")
        let next = try entry.rechecked(plan: fresh)
        #expect(next.context == context && next.id != entry.id)
        #expect(next.source.plan == fresh && next.manual == draft.options.upcomingNote)
        #expect(next.snapshot == nil && next.composition == nil && next.layout == nil)
        #expect(throws: (any Error).self) { try entry.rechecked(plan: old) }
        for field in [ReportLayout.Field.summary, .results] {
            var constrained = entry
            constrained.composition = nil
            constrained.layout = ReportLayout(name: "限定", title: "限定", audience: .team,
                                              blocks: [.init(field: field, heading: field.label)])
            let freshCopy = try constrained.rechecked(plan: fresh)
            #expect(freshCopy.layout == constrained.layout)
            #expect(freshCopy.snapshot == nil && freshCopy.composition == nil)
        }
        draft.options.includeLinks = true
        let linked = ReportEntry(context: context, source: .init(plan: old, links: old), content: .daily(draft))
        #expect(throws: (any Error).self) { try linked.rechecked(plan: fresh) }
    }

    @Test func forkPreservesOriginalAndHistory() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let archive = ReportArchive(home: home)
        let date = PlanPolicy.calendar.startOfDay(for: .now)
        let context = ReportContext(kind: .day, date: date, filter: .init())
        var entry = ReportEntry(context: context, source: .init(plan: ReportSourceStamp.digest(nil)),
                                content: .daily(.init(date: date, summary: "原稿")))
        let old = try archive.save(entry, id: UUID(), expected: nil, checkpoint: false)
        let path = home.appendingPathComponent(old.id.uuidString + ReportPolicy.file)
        let bytes = try Data(contentsOf: path)
        #expect(try archive.list().entries.count == 1)
        entry.id = UUID()
        entry.layout = ReportLayout(name: "团队", title: "工作", audience: .team,
                                    blocks: [.init(field: .summary, heading: "总结")])
        let next = try archive.save(entry, id: old.id, expected: old.revision, checkpoint: true)
        #expect(next.id != old.id)
        #expect(next.history.first?.id == old.current.id)
        #expect(try archive.read(next.id).current.layout == entry.layout)
        let rows = try archive.list().entries
        #expect(rows.first { $0.id == next.id }?.schema == ReportPolicy.schema)
        #expect(rows.contains { $0.id != next.id && $0.schema == ReportPolicy.legacy })
        #expect(try archive.read(old.id).schema == ReportPolicy.legacy)
        #expect(try Data(contentsOf: path) == bytes)
        #expect(try archive.list().entries.count == 2)
        try Data(bytes.prefix(bytes.count / 2)).write(to: path)
        #expect(try archive.list().unreadable == 1)
        entry.layout?.audience = .external
        #expect(throws: (any Error).self) { try entry.validate() }
    }
}
