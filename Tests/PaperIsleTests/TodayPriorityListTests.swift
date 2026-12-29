import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("个人今日重点、手动置顶与今日忽略")
struct TodayPriorityListTests {
    private typealias Index = OmniTodayIndex
    private typealias List = TodayPriorityList
    private typealias Context = TodayPriorityList.Context
    private enum F {
        static let monday = "2026-12-28", one = 1
        static let start = PlanClock(hour: 9, minute: .zero)
        static let late = PlanClock(hour: 15, minute: .zero)
        static let work = "整理文档", learning = "口语练习", remote = "sample", blocked = "实验作业"
        static let meeting = "开会", reading = "阅读", preparation = "准备"
        static let parent = "优先等级", first = "红色", second = "蓝色", last = "灰色"
        static let warning = "分级冲突"
        static let minutes = PlanCapacitySettings.defaultBlock
        static let elapsed = TimeInterval(PlanWorkPolicy.secondsPerMinute)
    }

    @Test("同等时限按绑定标识排序，继承隐去的上级，多标签只取最高级并提示")
    func boundPriorities() throws {
        let parentTag = try PlanFacet.local(F.parent), q1 = try PlanFacet.local(F.first)
        let q2 = try PlanFacet.local(F.second), q4 = try PlanFacet.local(F.last)
        let config = PlanQuadrantConfig(parentTagID: parentTag.id,
            tagIDs: [.q1: q1.id, .q2: q2.id, .q4: q4.id], horizon: .noDate)
        let parent = PlanItem(title: F.preparation, tags: [q2])
        let unbound = PlanItem(title: F.meeting, planned: day, due: day,
                               tags: [try PlanFacet.local(PlanQuadrant.q1.title)])
        let child = PlanItem(title: F.learning, planned: day, due: day, localParentID: parent.id)
        let conflicted = PlanItem(title: F.work, planned: day, due: day, tags: [q4, q1])
        let parentOnly = PlanItem(title: F.reading, planned: day, due: day, tags: [parentTag],
                                  localParentID: parent.id)
        let items = [parent, unbound, parentOnly, child, conflicted]
        let source = Context(items: items, catalog: nil, preferences: .init(quadrantConfig: config),
                             dependencies: [], pending: false)
        var choices = ActionPreferences.Values()
        choices.rules.count = ActionRules.Limits.count.upperBound
        let list = try List(page: page(source), context: source, values: choices, now: now)
        #expect(list.picks.map(\.id) == [conflicted.id, child.id, unbound.id, parentOnly.id])
        let conflict = try #require(list.picks.first)
        #expect(conflict.rank.reason.contains(PlanQuadrant.q1.title) && conflict.rank.reason.contains(F.warning))
        let selected = try page(source, filter: .init(query: F.learning))
        let filtered = try List(page: selected, context: source, values: choices, now: now)
        let inherited = try #require(filtered.picks.first)
        #expect(inherited.rank.reason.contains(PlanQuadrant.q2.title))
        #expect(inherited.rank.reason.contains(PlanQuadrantUI.inherited))
        #expect(inherited.row.item == child && filtered.picks.count == F.one)
        let plain = context(items)
        let withoutConfig = try List(page: page(plain), context: plain, values: choices, now: now)
        #expect(withoutConfig.picks.map(\.id) == [unbound.id, parentOnly.id, child.id, conflicted.id])
    }

    private let day: Date, now: Date, tomorrow: Date
    init() throws {
        let date = try WeekPolicy.decode(F.monday)
        day = date
        now = try #require(F.start.exactDate(on: date))
        tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.next, to: date))
    }

    private func context(_ items: [PlanItem], catalog: OmniCatalog? = nil,
                         pending: Bool = false, dependencies: [PlanDependency] = []) -> Context {
        Context(items: items, catalog: catalog, preferences: .init(), dependencies: dependencies, pending: pending)
    }

    private func page(_ input: Context, filter: Index.Filter = .init(), origin: PlanOrigin? = nil,
                      at date: Date? = nil) throws -> Index.Page {
        let personal = try Index.Personal(items: input.items, catalog: input.catalog,
                                          enabled: input.catalog != nil, preferences: input.preferences,
                                          origin: origin)
        return try personal.page(now: date ?? now, filter: filter)
    }

    @Test("按今日清单的搜索、来源和授权筛选，忽略等待核对的外部任务")
    func mixed() throws {
        let work = PlanItem(title: F.work, planned: day)
        var lesson = PlanItem(title: F.learning, origin: .markdown, planned: day)
        lesson.key = .init(library: UUID(), document: UUID())
        lesson.markdown = .init(line: F.one, text: F.learning, heading: nil)
        var remote = ActionFixture.item(F.remote)
        remote.planned = day
        let catalog = ActionFixture.catalog([remote])
        let items = [work, remote, lesson]
        let normal = context(items, catalog: catalog), all = try page(normal)
        let combined = try List(page: all, context: normal, values: .init(), now: now)
        #expect(Set(combined.picks.map(\.id)) == Set(items.map(\.id)))
        let offline = context(items)
        let local = try List(page: page(offline), context: offline, values: .init(), now: now)
        #expect(local.picks.map(\.id) == [work.id, lesson.id])
        let stale = context(items, catalog: catalog, pending: true)
        let pending = try List(page: all, context: stale, values: .init(), now: now)
        #expect(pending.picks.map(\.id) == [work.id, lesson.id])
        let selected = try page(normal, filter: .init(query: F.learning))
        let filtered = try List(page: selected, context: normal, values: .init(), now: now)
        #expect(filtered.picks.map(\.id) == [lesson.id])
        let external = try List(page: page(normal, origin: .omniFocus), context: normal, values: .init(), now: now)
        #expect(external.picks.map(\.id) == [remote.id])
    }

    @Test("依赖图基于全部任务，不能通过搜索或手动置顶推荐受阻子项")
    func hiddenDependency() throws {
        let parent = PlanItem(title: F.preparation, planned: day)
        let child = PlanItem(title: F.blocked, planned: day, localParentID: parent.id)
        let before = PlanItem(title: F.meeting)
        let edge = PlanDependency(predecessorID: before.id, successorID: parent.id)
        let input = context([before, child, parent], dependencies: [edge])
        let selected = try page(input, filter: .init(query: F.blocked))
        let row = try #require(selected.rows(in: .planned).first)
        let list = try List(page: selected, context: input, values: .init(), now: now)
        #expect(list.picks.isEmpty)
        #expect(throws: Problem.self) {
            try List.choosing(.focus, row: row, context: input, values: .init(), now: now)
        }
        let all = try List(page: page(input), context: input, values: .init(), now: now)
        #expect(all.picks.isEmpty)
    }

    @Test("同日多段只推荐一次，保留所有原始用时和排期，当前段结束后切换原因")
    func segments() throws {
        var task = PlanItem(title: F.learning, estimatedMinutes: PlanClock.minutesPerHour)
        try task.setScheduleParts([.init(day: day, clock: F.start, minutes: F.minutes),
                                   .init(day: day, clock: F.late, minutes: F.minutes, schedulePinned: true)])
        let work = PlanWorkSession(kind: .manual, spans: [.init(start: now.addingTimeInterval(-F.elapsed), end: now)])
        try task.recordWork(work)
        let due = PlanItem(title: F.work, planned: day, due: day)
        let input = context([due, task])
        let during = try List(page: page(input), context: input, values: .init(), now: now)
        #expect(during.picks.map(\.id) == [task.id, due.id])
        let picked = try #require(during.picks.first)
        #expect(picked.row.item == task && picked.row.todaySeconds == PlanWorkPolicy.secondsPerMinute)
        let end = try #require(task.scheduleParts?.first?.interval().end)
        let after = try List(page: page(input, at: end), context: input, values: .init(), now: end)
        #expect(after.picks.map(\.id) == [due.id, task.id])
        #expect(after.picks.last?.row.item == task)
    }

    @MainActor @Test("焦点和忽略共用本机偏好，重新读取仍有效，跨午夜和新实例都不继承")
    func savedChoices() throws {
        let directory = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: directory) }
        var remote = ActionFixture.item(F.remote)
        remote.planned = day
        let input = context([remote], catalog: ActionFixture.catalog([remote]))
        let current = try page(input), row = try #require(current.rows(in: .planned).first)
        let stored = ActionPreferences(home: directory)
        let ignored = try List.choosing(.ignore, row: row, context: input, values: stored.values, now: now)
        try stored.save(ignored)
        let saved = ActionPreferences(home: directory).values
        #expect(saved == ignored)
        let hidden = try List(page: current, context: input, values: saved, now: now)
        #expect(hidden.picks.isEmpty)
        let tomorrowList = try List(page: page(input, at: tomorrow), context: input, values: saved, now: tomorrow)
        #expect(tomorrowList.picks.map(\.id) == [remote.id])
        let pinned = try List.choosing(.focus, row: row, context: input, values: saved, now: now)
        #expect(pinned.focus == [remote.id] && pinned.ignored.isEmpty)
        remote.reviewID = UUID()
        let next = context([remote], catalog: ActionFixture.catalog([remote]))
        let newList = try List(page: page(next), context: next, values: pinned, now: now)
        #expect(newList.picks.first?.id == remote.reviewIdentity && newList.picks.first?.pinned == false)
        #expect(throws: Problem.self) {
            try List.choosing(.focus, row: row, context: next, values: saved, now: now)
        }
    }

    @Test("尊重聚焦数量和开关，已完成与未来任务不会挤入当前重点")
    func rules() throws {
        let work = PlanItem(title: F.work, planned: day)
        let study = PlanItem(title: F.learning, planned: day)
        let finished = PlanItem(title: F.preparation, status: .done, planned: day, completed: now)
        let later = PlanItem(title: F.reading, planned: tomorrow)
        let input = context([work, study, finished, later])
        let current = try page(input)
        var values = ActionPreferences.Values()
        values.rules.count = F.one
        try values.choose(.focus, item: study, now: now)
        try values.choose(.focus, item: finished, now: now)
        try values.choose(.focus, item: later, now: now)
        let pinned = try List(page: current, context: input, values: values, now: now)
        #expect(pinned.picks.map(\.id) == [study.id])
        values.rules.recommend = false
        let off = try List(page: current, context: input, values: values, now: now)
        #expect(off.picks.isEmpty)
        #expect(throws: Problem.self) {
            try List(page: current, context: input, values: .init(), now: tomorrow)
        }
    }
}
