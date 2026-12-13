import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct WeekArchiveTests {
    private enum Sample {
        static let prior = "2026-12-28", next = "2027-01-04"
        static let midweek = "2027-01-01", last = "2027-01-03"
        static let outside = "2027-01-11"
        static let title = "整理 API 变更记录", unrelated = "移交手册"
        static let summary = "完成发布\n核验回执", problems = "并发写入失败", improvements = "增加重试"
        static let hidden = "任务私有备注"
    }

    private func examples() throws -> [WeekSnapshot] {
        let first = try WeekPolicy.decode(Sample.prior), next = try WeekPolicy.decode(Sample.next)
        let item = PlanItem(title: Sample.title, status: .done, planned: first, completed: next, note: Sample.hidden)
        var late = try WeekSnapshot.capture(items: [item], start: first, at: next)
        late.notes = WeekNotes(summary: Sample.summary, problems: Sample.problems, improvements: Sample.improvements)
        let temp = PlanItem(title: Sample.unrelated, planned: next, extra: true)
        let waiting = try WeekSnapshot.capture(items: [temp], start: next, at: next)
        return [late, waiting]
    }

    @Test func newestFirstAndDateMatchingIncludesWholeCrossYearWeek() throws {
        let weeks = try examples()
        let index = try WeekArchive(snapshots: weeks)
        let rows = try index.search(" ")
        #expect(rows.map(\.start) == weeks.reversed().map(\.start))
        #expect(rows.last?.range == Sample.prior + " 至 " + Sample.last)
        let prior = try WeekPolicy.decode(Sample.prior)
        for date in [Sample.prior, Sample.midweek, Sample.last] {
            #expect(try index.search(date).map(\.start) == [prior])
        }
        #expect(try index.search(Sample.next).count == 1)
        #expect(try index.search(Sample.outside).isEmpty)
    }

    @Test func searchesAllNotesAndTaskTitlesWithoutTaskMetadata() throws {
        let index = try WeekArchive(snapshots: examples())
        let prior = try WeekPolicy.decode(Sample.prior)
        for text in ["  api ", "变更", "核验回执", "并发", "重试"] {
            #expect(try index.search(text).map(\.start) == [prior])
        }
        #expect(try index.search(Sample.hidden).isEmpty)
        #expect(try index.search("没有对应的任务").isEmpty)
        #expect(try WeekArchive(snapshots: []).search("").isEmpty)
    }

    @Test func filtersUseWholeWeekStatisticsIncludingTemporaryTasks() throws {
        let index = try WeekArchive(snapshots: examples())
        let open = try index.search("", filter: .open)
        let delayed = try index.search("", filter: .delayed)
        #expect(open.count == 1 && open.first?.stats.open == 1)
        #expect(open.first?.stats.rate == PlanCalendarLayout.valueMissing)
        #expect(delayed.count == 1 && delayed.first?.stats.delayed == 1)
        #expect(delayed.first?.stats.rate == "100%")
        #expect(try index.search(Sample.title, filter: .open).isEmpty)
        #expect(try index.search(Sample.unrelated, filter: .delayed).isEmpty)
        #expect(try index.search(Sample.problems, filter: .delayed).count == 1)
    }

    @Test func rejectsInvalidQueriesDuplicateSnapshotsAndInvalidNotes() throws {
        let weeks = try examples()
        let index = try WeekArchive(snapshots: weeks)
        let boundary = String(repeating: "字", count: PlannerLayout.filterLimit)
        #expect(try index.search(boundary).isEmpty)
        for term in [boundary + "字", "任务\n", "\u{0}复盘"] {
            #expect(throws: Problem.self) { try index.search(term) }
        }
        var saved = try #require(weeks.first)
        #expect(throws: Problem.self) { try WeekArchive(snapshots: [saved, saved]) }
        let overflow = Array(repeating: saved, count: WeekPolicy.maxWeeks + 1)
        #expect(throws: Problem.self) { try WeekArchive(snapshots: overflow) }
        saved.notes.summary = String(repeating: "字", count: PlanPolicy.maxNote + 1)
        #expect(throws: Problem.self) { try WeekArchive(snapshots: [saved]) }
    }

    @Test func cancelledQueryReturnsNoPartialRows() async throws {
        let index = try WeekArchive(snapshots: examples())
        let search = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try index.search(Sample.title)
        }
        await #expect(throws: CancellationError.self) { try await search.value }
    }
}
