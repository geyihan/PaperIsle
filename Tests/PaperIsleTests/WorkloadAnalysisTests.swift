import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("滚动工作负荷与延期风险")
struct WorkloadAnalysisTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let transitionWeeks = ["2026-03-02", "2026-10-26"]
        static let precedingDay = -1
        static let startOffset = 3, hour = 10, limitedCapacity = 2
        static let tick = OmniTodayIndex.afterDeadline
        static let invalid = Date(timeIntervalSinceReferenceDate: .nan)
        static let parent = "parent", child = "child", overridden = "override"
        static let reason = "交付日期调整", privateNote = "内部备注"
        static let customer = OmniCatalog.Folder(id: "folder", name: "东区", parentID: nil)
        static let project = OmniCatalog.Project(id: "current", name: "规划", folderID: customer.id)
        static let previous = PlanFacet(id: project.id, path: ["原目录", "原项目"])
        static let prefix = "验收项"
    }

    private typealias S = Sample
    private typealias Risk = WorkloadAnalysis.Risk
    private let today: Date, now: Date, tomorrow: Date, soonEnd: Date, end: Date

    init() throws {
        let monday = try WeekPolicy.decode(S.monday)
        let calendar = PlanPolicy.calendar
        let start = try #require(calendar.date(byAdding: .day, value: S.startOffset, to: monday))
        today = start
        now = try #require(calendar.date(byAdding: .hour, value: S.hour, to: start))
        tomorrow = try #require(calendar.dateInterval(of: .day, for: start)).end
        soonEnd = try #require(calendar.date(byAdding: .day, value: WorkloadPolicy.soonDays, to: start))
        end = try #require(calendar.date(byAdding: .day, value: PlanPolicy.weekDays, to: start))
    }

    private func scope(_ items: [PlanItem], catalog: OmniCatalog? = nil) throws -> WorkloadScope {
        try WorkloadScope(items: items, catalog: catalog, preferences: .init(), filter: .init(focus: end))
    }

    private func analyse(_ items: [PlanItem], capacity: Int = WorkloadPolicy.defaultCapacity,
                         catalog: OmniCatalog? = nil) throws -> WorkloadAnalysis {
        try WorkloadAnalysis(scope: scope(items, catalog: catalog), now: now, capacity: capacity)
    }

    private func move(_ from: Date?, _ to: Date?) -> PlanMove {
        PlanMove(from: from, to: to, reason: S.reason, at: now)
    }

    @Test("跨年连续七个本地自然日，计划和截止独立，日筛选只按计划命中")
    func rollingWindow() throws {
        let last = end.addingTimeInterval(-S.tick)
        let planned = PlanItem(title: "今日", status: .doing, planned: today, due: tomorrow)
        let extra = PlanItem(title: "临时", planned: tomorrow, due: tomorrow, extra: true)
        let dueOnly = PlanItem(title: "仅截止", due: now.addingTimeInterval(-S.tick))
        let edge = PlanItem(title: "末日", planned: last, due: last)
        let outside = PlanItem(title: "界外", planned: end, due: end)
        let cancelled = PlanItem(title: "已取消", status: .cancelled, planned: today, due: today)
        let done = PlanItem(title: "已完成", status: .done, planned: today, completed: now, due: today)
        let result = try analyse([planned, extra, dueOnly, edge, outside, cancelled, done])
        #expect(result.days.count == PlanPolicy.weekDays)
        #expect(result.days.first?.date == today && result.days.last?.date == PlanPolicy.calendar.startOfDay(for: last))
        #expect(result.days.map(\.planned) == [1, 1, 0, 0, 0, 0, 1])
        #expect(result.days.map(\.due) == [1, 2, 0, 0, 0, 0, 1])
        #expect(result.rows.count == 5 && result.atRisk == 3)
        #expect(try result.results(day: today).map(\.id) == [planned.id])
        #expect(try result.results(day: tomorrow).map(\.id) == [extra.id])
        #expect(try result.results(risk: .overdue, day: today).isEmpty)
        #expect(try result.results(risk: .overdue).map(\.id) == [dueOnly.id])
        #expect(try result.results(query: outside.title).map(\.id) == [outside.id])
        #expect(result.nextRefresh == tomorrow)
    }

    @Test("按本地自然日跨越夏令时切换周末，午夜前后各自归入正确的计划和截止日")
    func civilDays() throws {
        let calendar = PlanPolicy.calendar
        for week in S.transitionWeeks {
            let monday = try WeekPolicy.decode(week)
            let next = try #require(calendar.date(byAdding: .day, value: PlanPolicy.weekDays, to: monday))
            let sunday = try #require(calendar.date(byAdding: .day, value: S.precedingDay, to: next))
            let saturday = try #require(calendar.date(byAdding: .day, value: S.precedingDay, to: sunday))
            let before = next.addingTimeInterval(-S.tick)
            let weekend = PlanItem(title: S.reason, planned: sunday, due: before)
            let weekday = PlanItem(title: S.prefix, planned: next, due: next)
            let input = try scope([weekend, weekday])
            let page = try WorkloadAnalysis(scope: input, now: saturday, capacity: WorkloadPolicy.defaultCapacity)
            #expect(page.days.count == PlanPolicy.weekDays && Set(page.days.map(\.date)).count == PlanPolicy.weekDays)
            #expect(try page.results(risk: .soon).map(\.id) == [weekend.id])
            #expect(try page.results(day: sunday, basis: .due).map(\.id) == [weekend.id])
            #expect(try page.results(day: next, basis: .due).map(\.id) == [weekday.id])
            #expect(try page.results(day: next).map(\.id) == [weekday.id])
            for day in page.days {
                #expect(calendar.startOfDay(for: day.date) == day.date)
            }
        }
    }

    @Test("截止时刻相等仍属临近，过期后切换，临近区间只含今天和明天")
    func deadlineRefresh() throws {
        let expired = PlanItem(title: "逾期", due: now.addingTimeInterval(-S.tick))
        let exact = PlanItem(title: "此刻", due: now)
        let later = PlanItem(title: "稍后", due: now.addingTimeInterval(S.tick))
        let last = PlanItem(title: "明晚", due: soonEnd.addingTimeInterval(-S.tick))
        let next = PlanItem(title: "后天", due: soonEnd)
        let input = try scope([next, last, later, exact, expired])
        let result = try WorkloadAnalysis(scope: input, now: now, capacity: WorkloadPolicy.defaultCapacity)
        #expect(try result.results(risk: .overdue).map(\.id) == [expired.id])
        #expect(try result.results(risk: .soon).map(\.id) == [exact.id, later.id, last.id])
        #expect(result.nextRefresh == now.addingTimeInterval(S.tick))
        let refreshed = try WorkloadAnalysis(scope: input, now: result.nextRefresh, capacity: result.capacity)
        #expect(refreshed.id != result.id && refreshed.counts[.overdue] == 2 && refreshed.counts[.soon] == 2)
        #expect(refreshed.nextRefresh == result.nextRefresh.addingTimeInterval(S.tick))
        let rolled = try WorkloadAnalysis(scope: input, now: tomorrow, capacity: result.capacity)
        #expect(rolled.days.first?.date == tomorrow && rolled.counts[.overdue] == 3)
        #expect(try rolled.results(risk: .soon).map(\.id) == [last.id, next.id])
    }

    @Test("一条任务可有多种风险，汇总去重，改期只数原有计划的移动")
    func overlappingRisksAndMoves() throws {
        let prior = today.addingTimeInterval(-S.tick)
        let changes = [move(end, nil), move(nil, today), move(today, tomorrow)]
        let many = PlanItem(title: "复合风险", planned: tomorrow, original: end, due: prior, moves: changes)
        let soon = PlanItem(title: "即将到期", planned: tomorrow, due: tomorrow)
        let extra = PlanItem(title: "临时任务", status: .doing, planned: tomorrow, extra: true)
        let priorDeadline = PlanPolicy.calendar.startOfDay(for: prior).addingTimeInterval(-S.tick)
        let late = PlanItem(title: "旧计划", planned: prior, due: priorDeadline)
        let once = PlanItem(title: "只改一次", planned: today, original: end, moves: Array(changes.dropLast()))
        let items = [once, late, extra, soon, many]
        let result = try analyse(items, capacity: S.limitedCapacity)
        #expect(result.atRisk == 4 && result.rows.count == items.count)
        #expect(result.counts == [.overdue: 2, .conflict: 2, .slipped: 1, .soon: 1, .repeated: 1, .overload: 3])
        let repeated = try #require(result.rows.first { $0.id == many.id })
        #expect(repeated.moves == WorkloadPolicy.repeatedMoves)
        #expect(repeated.risks == [.overdue, .conflict, .repeated, .overload])
        #expect(result.rows.last?.id == once.id && result.rows.last?.moves == 1 && result.rows.last?.risks.isEmpty == true)
        #expect(try result.results(onlyRisk: true).map(\.id) == [late.id, many.id, soon.id, extra.id])
        #expect(try result.results(risk: .overload, onlyRisk: true, day: tomorrow).map(\.id) == [many.id, soon.id, extra.id])
        let within = try analyse(items, capacity: 3)
        #expect(within.counts[.overload] == 0 && within.atRisk == 3)
        #expect(within.days.map(\.planned) == result.days.map(\.planned))
    }

    @Test("精确时刻和继承时刻参与超期判断，同日仅有计划日或已改期的记录不借用旧时刻")
    func exactAndInheritedSchedule() throws {
        let exact = tomorrow.addingTimeInterval(S.tick), earlier = tomorrow
        let parent = PlanItem(title: S.parent, origin: .omniFocus, planned: tomorrow, due: exact,
                              remoteID: S.parent, remotePlan: tomorrow)
        let child = PlanItem(title: S.child, origin: .omniFocus, due: earlier, remoteID: S.child)
        let changed = PlanItem(title: S.overridden, origin: .omniFocus, planned: tomorrow, due: earlier,
                               remoteID: S.overridden, remotePlan: today)
        let local = PlanItem(title: "仅计划日", planned: exact, due: earlier)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [S.parent, S.child, S.overridden],
                                  parents: [S.child: S.parent], tags: [],
                                  plannedDates: [S.parent: exact, S.overridden: now], displayOnly: [])
        let result = try analyse([parent, child, changed, local], capacity: 3, catalog: catalog)
        #expect(try result.results(risk: .conflict).map(\.id) == [child.id])
        #expect(result.counts[.overload] == 4 && result.counts[.soon] == 4 && result.atRisk == 4)
        #expect(try result.results(day: tomorrow).map(\.id) == [child.id, changed.id, local.id, parent.id])
        let inherited = try #require(result.rows.first { $0.id == child.id })
        #expect(inherited.task.schedule?.inherited == true && inherited.task.schedule?.time == exact)
        #expect(inherited.task.item.planned == nil)
        #expect(result.days.first { $0.date == tomorrow }?.planned == 4)
    }

    @Test("按最高风险、截止和计划排序，同一时刻保留来源顺序，七日之外仍判断延期")
    func priorityAndStableTies() throws {
        let overdue = PlanItem(title: "逾期", due: today)
        let conflict = PlanItem(title: "超期", planned: end, due: soonEnd)
        let slipped = PlanItem(title: "计划已过", planned: today.addingTimeInterval(-S.tick))
        let soon = PlanItem(title: "临近", due: now)
        let repeated = PlanItem(title: "改期", original: end, moves: [move(end, today), move(today, nil)])
        let first = PlanItem(title: "乙", planned: today)
        let second = PlanItem(title: "甲", planned: today)
        let later = PlanItem(title: "未排期有截止", due: end)
        let withPlan = PlanItem(title: "远期", planned: end, due: end)
        let none = PlanItem(title: "无日期")
        let result = try analyse([none, later, first, second, repeated, soon, slipped, conflict, overdue, withPlan],
                                 capacity: WorkloadPolicy.capacityRange.lowerBound)
        let expected = [overdue, conflict, slipped, soon, repeated, first, second, withPlan, later, none]
        #expect(result.rows.map(\.id) == expected.map(\.id))
        #expect(Set(result.rows.map(\.id)).count == result.rows.count)
        #expect(result.atRisk == 7 && result.counts[.overload] == 2)
        #expect(try result.results(risk: .conflict).map(\.id) == [conflict.id])
        #expect(try result.results(risk: .repeated).map(\.id) == [repeated.id])
    }

    @Test("组合筛选只检索任务名和当前路径，不搜索旧项目、标识或本机备注")
    func searchAndCurrentPath() throws {
        let item = PlanItem(title: "API 核验", planned: today, due: now, project: S.previous, note: S.privateNote)
        let other = PlanItem(title: "核验一", planned: tomorrow, project: S.previous)
        let outside = PlanItem(title: "核验二", planned: today)
        let catalog = OmniCatalog(folders: [S.customer], projects: [S.project], taskIDs: [], parents: [:])
        let result = try analyse([item, other, outside], catalog: catalog)
        let path = [S.customer.name, S.project.name].joined(separator: PlanPolicy.separator)
        #expect(try result.results(query: path).map(\.id) == [item.id, other.id])
        #expect(try result.results(day: today, query: " api ").map(\.id) == [item.id])
        #expect(try result.results(risk: .soon, day: tomorrow, query: path).isEmpty)
        #expect(try result.results(onlyRisk: true, day: today, query: S.customer.name).map(\.id) == [item.id])
        #expect(try result.results(query: "  ").map(\.id) == result.rows.map(\.id))
        for term in [S.previous.name, S.privateNote, item.id.uuidString, S.project.id] {
            #expect(try result.results(query: term).isEmpty)
        }
    }

    @Test("空范围仍提供七日零值，拒绝容量、日期及搜索词越界")
    func invalidInputsAndEmptyChart() throws {
        let empty = try scope([])
        for capacity in [WorkloadPolicy.capacityRange.lowerBound, WorkloadPolicy.capacityRange.upperBound] {
            let result = try WorkloadAnalysis(scope: empty, now: now, capacity: capacity)
            #expect(result.capacity == capacity && result.days.count == PlanPolicy.weekDays)
            #expect(result.days.allSatisfy { $0.due == .zero && $0.planned == .zero })
            #expect(result.rows.isEmpty && result.atRisk == .zero && result.nextRefresh == tomorrow)
            #expect(Risk.allCases.allSatisfy { result.counts[$0] == .zero })
        }
        for capacity in [Int.min, WorkloadPolicy.capacityRange.lowerBound - 1, WorkloadPolicy.capacityRange.upperBound + 1, Int.max] {
            #expect(throws: Problem.self) { try WorkloadAnalysis(scope: empty, now: now, capacity: capacity) }
        }
        for invalid in [S.invalid, PlanPolicy.earliest.addingTimeInterval(-S.tick), PlanPolicy.latest] {
            #expect(throws: Problem.self) {
                try WorkloadAnalysis(scope: empty, now: invalid, capacity: WorkloadPolicy.defaultCapacity)
            }
        }
        let page = try analyse([])
        for day in [S.invalid, today.addingTimeInterval(-S.tick), now, end] {
            #expect(throws: Problem.self) { try page.results(day: day) }
        }
        let limit = String(repeating: "字", count: PlannerLayout.filterLimit)
        #expect(try page.results(query: limit).isEmpty)
        for invalid in [limit + "字", "换\n行", "\u{0}"] {
            #expect(throws: Problem.self) { try page.results(query: invalid) }
        }
    }

    @Test("达到计划容量上限时超限标记覆盖全部当天任务，末项仍可搜索")
    func fullSnapshot() throws {
        let items = (Int.zero..<PlanPolicy.maxItems).map {
            PlanItem(title: S.prefix + String($0), planned: today, due: now)
        }
        let page = try analyse(items, capacity: WorkloadPolicy.capacityRange.upperBound)
        #expect(page.rows.count == items.count && page.atRisk == items.count)
        #expect(page.counts[.overload] == items.count && page.counts[.soon] == items.count)
        #expect(page.days.first?.planned == items.count && page.days.first?.due == items.count)
        let last = try #require(items.last)
        #expect(try page.results(risk: .overload, day: today, query: last.title).map(\.id) == [last.id])
    }

    @Test("取消构建和筛选不产生部分结果，空范围及空搜索同样检查取消")
    func cancellation() async throws {
        let empty = try scope([]), page = try analyse([])
        let build = Task.detached { [now] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try WorkloadAnalysis(scope: empty, now: now, capacity: WorkloadPolicy.defaultCapacity)
        }
        let search = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try page.results()
        }
        await #expect(throws: CancellationError.self) { try await build.value }
        await #expect(throws: CancellationError.self) { try await search.value }
    }
}
