import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct WeekFollowUpTests {
    private enum Sample {
        static let start = "2026-12-28", forward = "2027-01-04"
        static let sunday = PlanPolicy.weekDays - 1
        static let hour = 14
        static let title = "核对上线计划", after = "确认 API 发布", note = "仅限本机备注"
        static let first = PlanFacet(id: "service", path: ["交付", "服务"])
        static let latest = PlanFacet(id: "upgrade", path: ["研发", "升级"])
        static let tag = PlanFacet(id: "api", path: ["审阅", "接口"])
        static let revised = PlanFacet(id: "docs", path: ["上线", "文档"])
        static let remote = "remoteTask"
    }

    private func snapshot(_ items: [PlanItem]) throws -> WeekSnapshot {
        let start = try WeekPolicy.decode(Sample.start)
        return try WeekSnapshot.capture(items: items, start: start, at: start)
    }

    @Test func currentStatusControlsCountsWithoutChangingSnapshotMembershipOrOrder() throws {
        let monday = try WeekPolicy.decode(Sample.start), next = try WeekPolicy.decode(Sample.forward)
        let sunday = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.sunday, to: monday))
        var moved = PlanItem(title: Sample.title, planned: sunday)
        var finished = PlanItem(title: Sample.title, planned: monday)
        var unplanned = PlanItem(title: "额外排查", status: .done, planned: monday, completed: sunday, extra: true)
        var cancelled = PlanItem(title: "已撤销", planned: monday)
        let week = try snapshot([moved, finished, unplanned, cancelled])
        moved.planned = next
        moved.status = .doing
        finished.status = .done
        finished.completed = next
        unplanned.planned = nil
        unplanned.completed = nil
        unplanned.status = .todo
        cancelled.status = .cancelled
        let added = PlanItem(title: Sample.title, planned: monday)
        let result = try WeekFollowUp(week: week, items: [added, unplanned, moved, finished, cancelled])
        #expect(result.rows.map(\.entry) == week.entries)
        #expect(result.count(.all) == week.entries.count)
        #expect(result.count(.open) == 2 && result.count(.done) == 1)
        #expect(result.count(.cancelled) == 1 && result.count(.unavailable) == 0)
        #expect(week.stats.finished == 0 && week.stats.extras == 1 && week.stats.open == 3)
        let pending = try result.search(" ", filter: .open)
        #expect(pending.map(\.id) == [unplanned.id, moved.id])
        #expect(pending.allSatisfy { $0.moved && $0.canToggle && $0.canEdit })
        #expect(pending.last?.date == sunday && pending.last?.current?.planned == next)
        #expect(pending.first?.current?.planned == nil && pending.first?.entry.extra == true)
        let closed = try #require(result.rows.first { $0.filter == .done })
        #expect(closed.id == finished.id && closed.canToggle && !closed.moved)
        let dropped = try #require(result.rows.first { $0.filter == .cancelled })
        #expect(dropped.canEdit && !dropped.canToggle)
    }

    @Test func unavailableRowsNeverMatchByNameOrExposeUnrelatedCurrentData() throws {
        let start = try WeekPolicy.decode(Sample.start)
        let removed = PlanItem(title: Sample.title, planned: start)
        let original = PlanItem(title: Sample.title, planned: start)
        var remote = PlanItem(title: Sample.title, origin: .omniFocus, planned: start, remoteID: Sample.remote)
        let week = try snapshot([removed, original, remote])
        let replacement = PlanItem(title: Sample.title, planned: start)
        let mismatch = PlanItem(id: original.id, title: Sample.after, origin: .omniFocus,
                                planned: start, remoteID: "unrelated")
        remote.missing = true
        remote.title = Sample.after
        let result = try WeekFollowUp(week: week, items: [replacement, mismatch, remote])
        #expect(result.count(.unavailable) == week.entries.count)
        #expect(result.count(.open) == 0)
        #expect(result.rows.allSatisfy { $0.current == nil && !$0.canEdit && !$0.canToggle && !$0.moved })
        #expect(Set(result.rows.compactMap(\.unavailableReason)).count == week.entries.count)
        #expect(try result.search(Sample.after, filter: .all).isEmpty)
        #expect(try result.search(Sample.title, filter: .unavailable).map(\.id) == week.entries.map(\.id))
        remote.missing = false
        let restored = try WeekFollowUp(week: week, items: [remote])
        let row = try #require(restored.rows.first { $0.id == remote.id })
        #expect(row.current == remote && row.canEdit && !row.canToggle && row.unavailableReason == nil)
    }

    @Test func markdownAndRemoteRowsUseLocalDaysAndDifferentProgressPermissions() throws {
        let start = try WeekPolicy.decode(Sample.start)
        let later = try #require(PlanPolicy.calendar.date(byAdding: .hour, value: Sample.hour, to: start))
        var markdown = PlanItem(title: Sample.title, origin: .markdown, planned: start,
                                key: EntryKey(library: UUID(), document: UUID()),
                                markdown: PlanMarkdown(line: 1, text: "文档原文", heading: nil))
        let remote = PlanItem(title: Sample.after, origin: .omniFocus, status: .done,
                              planned: start, remoteID: Sample.remote)
        let week = try snapshot([markdown, remote])
        markdown.planned = later
        let result = try WeekFollowUp(week: week, items: [remote, markdown])
        let local = try #require(result.rows.first { $0.id == markdown.id })
        #expect(local.date == start && !local.moved && local.canEdit && local.canToggle)
        let external = try #require(result.rows.first { $0.id == remote.id })
        #expect(external.filter == .done && external.canEdit && !external.canToggle)
        #expect(try result.search("文档原文", filter: .all).isEmpty)
    }

    @Test func searchFindsBothRevisionsAndOnlyPublicDisplayFields() throws {
        let start = try WeekPolicy.decode(Sample.start)
        var item = PlanItem(title: Sample.title, planned: start, project: Sample.first,
                            tags: [Sample.tag], note: Sample.note)
        let week = try snapshot([item])
        item.title = Sample.after
        item.project = Sample.latest
        item.tags = [Sample.revised]
        let result = try WeekFollowUp(week: week, items: [item])
        for term in [Sample.title, " api ", "交付", "升级", "审阅", "文档"] {
            #expect(try result.search(term, filter: .open).map(\.id) == [item.id])
            #expect(try result.search(term, filter: .done).isEmpty)
        }
        for term in [Sample.note, item.id.uuidString, Sample.latest.id] {
            #expect(try result.search(term, filter: .all).isEmpty)
        }
    }

    @Test func rejectsDuplicateIdentitiesInvalidRecordsAndOversizedInput() throws {
        let start = try WeekPolicy.decode(Sample.start)
        let item = PlanItem(title: Sample.title, planned: start)
        let remote = PlanItem(title: Sample.title, origin: .omniFocus, planned: start, remoteID: Sample.remote)
        var duplicate = remote
        duplicate.id = UUID()
        let week = try snapshot([item])
        let oversized = Array(repeating: item, count: PlanPolicy.maxItems + 1)
        for invalid in [[item, item], [remote, duplicate], [PlanItem(title: "")], oversized,
                        [PlanItem(title: Sample.title, planned: Date(timeIntervalSince1970: .nan))]] {
            #expect(throws: Problem.self) { try WeekFollowUp(week: week, items: invalid) }
        }
        let empty = try WeekFollowUp(week: snapshot([]), items: [item])
        #expect(empty.rows.isEmpty && empty.count(.all) == 0)
        let limit = String(repeating: "字", count: PlannerLayout.filterLimit)
        #expect(try empty.search(limit, filter: .all).isEmpty)
        for query in [limit + "字", "换\n行", "\u{0}"] {
            #expect(throws: Problem.self) { try empty.search(query, filter: .all) }
        }
        var invalid = week
        invalid.notes.problems = "\u{0}"
        let damaged = invalid
        #expect(throws: Problem.self) { try WeekFollowUp(week: damaged, items: [item]) }
    }

    @Test func cancelledOperationNeverProducesPartialResults() async throws {
        let week = try snapshot([])
        let result = try WeekFollowUp(week: week, items: [])
        let build = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try WeekFollowUp(week: week, items: [])
        }
        let search = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try result.search("", filter: .all)
        }
        await #expect(throws: CancellationError.self) { try await build.value }
        await #expect(throws: CancellationError.self) { try await search.value }
    }
}
