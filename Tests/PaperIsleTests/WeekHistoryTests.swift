import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct WeekHistoryTests {
    private enum Sample {
        static let monday = "2027-01-04", previous = "2026-12-28"
        static let first = "2026-10-19", before = "2026-10-12", after = "2027-01-11"
        static let name = "核对发布记录"
        static let topic = PlanFacet(id: "docs", path: ["交付", "文档"])
        static let focus = PlanFacet(id: "priority", path: ["工作", "紧急"])
        static let urgent = PlanFacet(id: "alert", path: ["值班", "紧急"])
    }

    private func capture(_ date: Date, _ items: [PlanItem]) throws -> WeekSnapshot {
        try WeekSnapshot.capture(items: items, start: date, at: date)
    }

    @Test func includesTwelveCalendarMondaysAndLeavesMissingWeeksBlank() throws {
        let monday = try WeekPolicy.decode(Sample.monday)
        let prior = try WeekPolicy.decode(Sample.previous)
        let first = try WeekPolicy.decode(Sample.first)
        let outside = try [Sample.before, Sample.after].map(WeekPolicy.decode)
        var saved = try outside.map { day in
            try capture(day, [PlanItem(title: "范围外", planned: day, project: Sample.topic)])
        }
        saved.append(try capture(prior, [PlanItem(title: Sample.name, planned: prior)]))
        saved.append(try capture(first, [PlanItem(title: "早期工作", status: .done, planned: first, completed: first)]))
        let live = try capture(monday, [PlanItem(title: "跨年工作", planned: monday)])
        let history = try WeekHistory.make(start: monday, snapshots: saved, live: live)
        #expect(history.points.count == WeekHistory.length)
        #expect(history.points.first?.start == first && history.points.first?.counts.rate == "100%")
        #expect(history.points.last?.source == .live && history.points.last?.start == monday)
        #expect(history.points.filter { $0.source == .archived }.map(\.start) == [first, prior])
        #expect(history.points.first(where: { $0.start == prior })?.counts.rate == "0%")
        let gaps = history.points.filter { $0.source == .missing }
        #expect(gaps.count == WeekHistory.length - 3)
        #expect(gaps.allSatisfy { $0.counts.rate == PlanCalendarLayout.valueMissing })
        #expect(history.totals.total == 3 && history.totals.finished == 1)
        #expect(history.projects.map(\.id) == [PlanProjection.unassigned])
    }

    @Test func snapshotWinsEvenWhenLiveChangesAndMultiTagTasksOnlyCountOnceInTotals() throws {
        let monday = try WeekPolicy.decode(Sample.monday)
        let item = PlanItem(title: Sample.name, status: .done, planned: monday, completed: monday,
                            project: Sample.topic, tags: [Sample.focus, Sample.urgent])
        let cancelled = PlanItem(title: "已取消", status: .cancelled, planned: monday,
                                 project: Sample.topic, tags: [Sample.focus])
        let extra = PlanItem(title: "临时工作", status: .done, planned: monday, completed: monday, extra: true)
        let missing = PlanItem(title: "已失联", origin: .omniFocus, planned: monday, remoteID: "missing", missing: true)
        let saved = try capture(monday, [item, cancelled, extra, missing])
        let live = try capture(monday, [PlanItem(title: "后续变更", planned: monday)])
        let history = try WeekHistory.make(start: monday, snapshots: [saved], live: live)
        #expect(history.points.last?.source == .archived)
        #expect(history.totals == saved.stats && history.totals.occurrences == 2)
        #expect(history.totals.entryCount == saved.entries.count)
        #expect(history.totals.rate == "100%" && history.totals.cancelled == 1)
        #expect(history.totals.plannedPercent == 50 && history.totals.extraPercent == 50)
        let group = try #require(history.projects.first { $0.id == Sample.topic.id })
        #expect(group.path == Sample.topic.fullName && group.counts.rate == "100%")
        #expect(group.counts.cancelled == 1 && group.counts.occurrences == 1)
        let spare = try #require(history.projects.first { $0.id == PlanProjection.unassigned })
        #expect(spare.counts.rate == PlanCalendarLayout.valueMissing && spare.counts.extras == 1)
        #expect(history.tags.count == 3)
        #expect(history.tags.first { $0.id == Sample.urgent.id }?.counts.rate == "100%")
        #expect(history.tags.first { $0.id == Sample.focus.id }?.counts.rate == "100%")
    }

    @Test func cancelledOnlyWeekPreservesEntriesWithoutWorkloadGroupsOrMovementRanking() throws {
        let monday = try WeekPolicy.decode(Sample.monday), prior = try WeekPolicy.decode(Sample.previous)
        let move = PlanMove(from: prior, to: monday, reason: Sample.name, at: prior)
        let items = [false, true].map { extra in
            PlanItem(title: Sample.name, status: .cancelled, planned: monday, original: prior, extra: extra,
                     project: Sample.topic, tags: [Sample.focus, Sample.urgent], moves: [move])
        }
        let saved = try capture(monday, items)
        let history = try WeekHistory.make(start: monday, snapshots: [saved], live: capture(monday, []))
        let totals = history.totals
        #expect(history.points.last?.source == .archived && history.points.last?.counts == totals)
        #expect(totals.entryCount == items.count && totals.cancelled == items.count)
        #expect(totals.rate == PlanCalendarLayout.valueMissing && totals.occurrences == .zero)
        #expect(totals.open == .zero && totals.delayed == .zero)
        #expect(totals.plannedPercent == nil && totals.extraPercent == nil)
        #expect(history.projects.isEmpty && history.tags.isEmpty && history.movements.isEmpty)
        #expect(saved.entries.allSatisfy { $0.moveCount == 1 && $0.delay == .none })
    }

    @Test func laterCancellationLeavesEarlierFrozenWorkAndMoveCountsIntact() throws {
        let monday = try WeekPolicy.decode(Sample.monday), prior = try WeekPolicy.decode(Sample.previous)
        let first = try WeekPolicy.decode(Sample.first)
        let initial = PlanMove(from: first, to: prior, reason: Sample.name, at: first)
        var item = PlanItem(title: Sample.name, planned: prior, original: first, moves: [initial])
        let saved = try capture(prior, [item])
        item.status = .cancelled
        item.planned = monday
        item.moves.append(.init(from: prior, to: monday, reason: Sample.name, at: prior))
        let history = try WeekHistory.make(start: monday, snapshots: [saved], live: capture(monday, [item]))
        #expect(history.totals.total == 1 && history.totals.open == 1 && history.totals.cancelled == 1)
        #expect(history.movements.first?.count == 1 && history.movements.first?.latestWeek == prior)
        #expect(history.points.last?.counts.rate == PlanCalendarLayout.valueMissing)
    }

    @Test func repeatedTaskKeepsHighestCumulativeCounterAndUsesLatestDisplayNames() throws {
        let monday = try WeekPolicy.decode(Sample.monday)
        let prior = try WeekPolicy.decode(Sample.previous)
        let first = try WeekPolicy.decode(Sample.first)
        let initial = PlanMove(from: first, to: prior, reason: "等待复核", at: first)
        let next = PlanMove(from: prior, to: monday, reason: "补充资料", at: prior)
        var task = PlanItem(title: Sample.name, planned: prior, original: first, project: Sample.topic, moves: [initial])
        let previous = try capture(prior, [task])
        task.title = "复核项目验收"
        task.planned = monday
        task.moves.append(next)
        task.project = PlanFacet(id: Sample.topic.id, path: ["交接文档"])
        let other = PlanItem(title: "一次改期", planned: monday, original: prior, moves: [next])
        let live = try capture(monday, [task, other])
        let history = try WeekHistory.make(start: monday, snapshots: [previous], live: live)
        #expect(history.movements.map(\.id) == [task.id, other.id])
        #expect(history.movements.map(\.count) == [2, 1])
        #expect(history.movements.first?.title == task.title)
        #expect(history.movements.first?.latestWeek == monday)
        let previousOnly = try WeekHistory.make(start: monday, snapshots: [previous], live: capture(monday, []))
        #expect(previousOnly.movements.first?.latestWeek == prior)
        #expect(previousOnly.movements.first?.id == task.id)
        #expect(history.projects.first?.path == task.project?.fullName && history.projects.first?.counts.total == 2)
        #expect(history.totals.total == 3)
    }

    @Test func noPlanNoDenominatorAndManyGroupsRemainAccessible() throws {
        let monday = try WeekPolicy.decode(Sample.monday)
        let live = try capture(monday, [])
        let empty = try WeekHistory.make(start: monday, snapshots: [], live: live)
        #expect(empty.totals.plannedPercent == nil && empty.totals.extraPercent == nil)
        #expect(empty.projects.isEmpty && empty.tags.isEmpty && empty.movements.isEmpty)
        let items = (0...PlanCalendarLayout.weekPreview).map { number in
            let facet = PlanFacet(id: "tag_\(number)", path: ["标签 \(number)"])
            return PlanItem(title: Sample.name, planned: monday, extra: true, tags: [facet])
        }
        let report = try WeekHistory.make(start: monday, snapshots: [], live: capture(monday, items))
        #expect(report.tags.count == items.count)
        #expect(report.totals.rate == PlanCalendarLayout.valueMissing)
        #expect(report.totals.plannedPercent == 0 && report.totals.extraPercent == 100)
    }

    @Test func invalidDatesDuplicateWeeksAndStaleLiveDataAreRejected() throws {
        let monday = try WeekPolicy.decode(Sample.monday)
        let prior = try WeekPolicy.decode(Sample.previous)
        let live = try capture(monday, [])
        for date in [prior, .distantPast, .distantFuture] {
            #expect(throws: Problem.self) { try WeekHistory.make(start: date, snapshots: [], live: live) }
        }
        #expect(throws: Problem.self) { try WeekHistory.make(start: monday, snapshots: [live, live], live: live) }
        let oversized = Array(repeating: live, count: WeekPolicy.maxWeeks + 1)
        #expect(throws: Problem.self) { try WeekHistory.make(start: monday, snapshots: oversized, live: live) }
    }

    @Test func cancelledQueryDoesNotReturnPartialResults() async throws {
        let monday = try WeekPolicy.decode(Sample.monday)
        let live = try capture(monday, [])
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try WeekHistory.make(start: monday, snapshots: [], live: live)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
