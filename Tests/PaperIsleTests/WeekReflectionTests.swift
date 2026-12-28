import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("所选周的计划、实际与本机复盘")
struct WeekReflectionTests {
    private enum Fixture {
        static let monday = "2026-12-28"
        static let title = "示例章节笔记", note = "示例补充材料", tag = "示例课程"
        static let remote = "weeklyLesson.0", other = "weeklyLesson"
        static let estimate = 35, actual = 50, shorter = 30
        static let one = 1, two = 2, three = 3, four = 4
        static let before = 32, after = 25, clock = PlanClock(hour: 9, minute: .zero), part = 10
    }

    private let start, next, previous: Date
    private var filter: PlanFilter { .init(scope: .week, focus: start) }

    init() throws {
        let monday = try WeekPolicy.decode(Fixture.monday)
        start = monday
        next = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
        previous = try #require(WeekPolicy.shift(monday, by: WeekPolicy.prior))
    }

    private func done(planned: Date?, at: Date, extra: Bool = false) -> PlanItem {
        PlanItem(title: Fixture.title, status: .done, planned: planned, completed: at, extra: extra,
                 note: Fixture.note, estimatedMinutes: Fixture.estimate, actualMinutes: Fixture.actual)
    }

    @Test("跨年周采用左闭右开区间，跨周、无排期、超额互斥")
    func boundaries() throws {
        let regular = done(planned: start, at: start)
        let later = done(planned: start, at: next)
        let earlier = done(planned: previous, at: start)
        let free = done(planned: nil, at: start)
        let extra = done(planned: previous, at: start, extra: true)
        let pending = PlanItem(title: Fixture.title, status: .doing, planned: start)
        let cancelled = PlanItem(title: Fixture.title, status: .cancelled, planned: start)
        let lost = PlanItem(title: Fixture.title, origin: .omniFocus, status: .done, planned: start,
                            completed: start, remoteID: Fixture.remote, missing: true)
        let items = [regular, later, earlier, free, extra, pending, cancelled, lost]
        let result = try WeekReflection(items: items, preferences: .init(), filter: filter, now: next)
        #expect(result.planned == Fixture.three)
        #expect(result.completedElsewhere == Fixture.one && result.open == Fixture.one)
        #expect(result.completed == Fixture.four && result.finished == Fixture.one)
        #expect(result.undated == Fixture.one && result.crossWeek == Fixture.one && result.extra == Fixture.one)
        #expect(result.completed == result.finished + result.crossWeek + result.undated + result.extra)
        #expect(result.samples.map(\.id) == [regular.reviewIdentity])
        let subsequent = try WeekReflection(items: items, preferences: .init(), filter: .init(focus: next), now: next)
        #expect(subsequent.planned == .zero && subsequent.completed == Fixture.one)
        #expect(subsequent.crossWeek == Fixture.one && subsequent.samples.isEmpty)
    }

    @Test("排除父项和里程碑，估时、实耗不跨任务拼接，偏差保留正负")
    func pairedSamples() throws {
        let parent = done(planned: start, at: start)
        var child = done(planned: start, at: start)
        child.localParentID = parent.id
        var early = done(planned: start, at: start)
        early.actualMinutes = Fixture.shorter
        var milestone = done(planned: start, at: start)
        milestone.milestone = true
        var estimateOnly = done(planned: start, at: start)
        estimateOnly.actualMinutes = nil
        var actualOnly = done(planned: start, at: start)
        actualOnly.estimatedMinutes = nil
        let items = [parent, child, early, milestone, estimateOnly, actualOnly]
        let result = try WeekReflection(items: items, preferences: .init(), filter: filter, now: next)
        #expect(result.finished == items.count && result.eligible == Fixture.four)
        #expect(result.samples.map(\.id) == [child.id, early.id])
        #expect(result.estimated == Fixture.estimate * Fixture.two)
        #expect(result.actual == Fixture.actual + Fixture.shorter && result.over == Fixture.one)
        #expect(result.delta == result.actual - result.estimated)
        let missing = try WeekReflection(items: [estimateOnly, actualOnly], preferences: .init(), filter: filter, now: next)
        #expect(missing.samples.isEmpty && missing.comparison == WeekReflection.Copy.noSamples)
        #expect(missing.insights(for: .study).contains(WeekReflection.Copy.missed(Fixture.two)))
    }

    @Test("未启用扩展时，标签和来源仍生效，未知时间不回退到排期，复制不泄露任务内容")
    func localScope() throws {
        let tag = try PlanFacet.local(Fixture.tag)
        var task = done(planned: start, at: start)
        task.tags = [tag]
        let unknown = PlanItem(title: Fixture.title, origin: .markdown, status: .done, planned: start,
                               key: .init(library: UUID(), document: UUID()), tags: [tag],
                               markdown: .init(line: Fixture.one, text: Fixture.note, heading: nil))
        let omitted = done(planned: previous, at: start)
        var selected = filter
        selected.selected = [tag.id]
        let items = [task, unknown, omitted]
        let report = try WeekReflection(items: items, preferences: .init(), filter: selected, now: next)
        #expect(report.planned == Fixture.two && report.unknown == Fixture.one)
        #expect(report.completed == Fixture.one && report.finished == Fixture.one)
        for lens in WeekReflection.Lens.allCases {
            let text = report.summary(for: lens)
            #expect(text.contains(lens.nextStep))
            #expect(!text.contains(Fixture.title) && !text.contains(Fixture.note))
            #expect(!text.contains(Fixture.tag) && !text.contains(task.id.uuidString))
        }
        selected.source = .local
        let local = try WeekReflection(items: items, preferences: .init(), filter: selected, now: next)
        #expect(local.planned == Fixture.one && local.unknown == .zero)
        #expect(throws: (any Error).self) {
            try WeekReflection(items: items, preferences: .init(hidden: [tag.id]), filter: selected, now: next)
        }
    }

    @Test("重复任务按执行实例匹配并取本次同步估时，异常和未来完成不计入")
    func occurrences() throws {
        let active = PlanItem(reviewID: UUID(), title: Fixture.title, origin: .omniFocus, status: .todo, planned: start,
                              remoteID: Fixture.other, estimatedMinutes: Fixture.shorter)
        let previousExecution = PlanItem(reviewID: active.id, title: Fixture.title, origin: .omniFocus, status: .done,
                                         planned: start, completed: start, remoteID: Fixture.remote, actualMinutes: Fixture.actual)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Fixture.remote, Fixture.other], parents: [:],
                                  tags: [], plannedDates: [:], displayOnly: [], completionStates: [
                                    Fixture.remote: .init(repeating: true, past: true, modified: nil),
                                    Fixture.other: .init(repeating: true, past: false, modified: nil)
                                  ], taskMeta: [
                                    Fixture.remote: .init(estimatedMinutes: Fixture.estimate), Fixture.other: .init()
                                  ])
        let future = done(planned: start, at: next)
        let result = try WeekReflection(items: [active, previousExecution, future], preferences: .init(), filter: filter,
                                        catalog: catalog, now: start)
        #expect(result.samples.map(\.id) == [previousExecution.reviewIdentity])
        #expect(result.estimated == Fixture.estimate && result.actual == Fixture.actual)
        #expect(result.unknown == Fixture.one && result.completed == Fixture.one)
        let day = PlanFilter(scope: .day, focus: start)
        let summary = try DayRoutineModel.eveningSummary(in: [active, previousExecution], today: start,
                                                        catalog: catalog, preferences: .init(), filter: day)
        #expect(summary.completedToday == [previousExecution] && summary.totalActualMinutes == Fixture.actual)
        var duplicate = active
        duplicate.reviewID = previousExecution.reviewIdentity
        #expect(throws: (any Error).self) {
            try WeekReflection(items: [previousExecution, duplicate], preferences: .init(), filter: filter, now: next)
        }
        #expect(throws: (any Error).self) {
            try DayRoutineModel.eveningSummary(in: [previousExecution, duplicate], today: start,
                                               catalog: nil, preferences: .init(), filter: day)
        }
    }

    @Test("排除受依赖阻塞的待办，空范围没有推断，非法时长和未来周拒绝计算")
    func availability() throws {
        let prerequisite = PlanItem(title: Fixture.title, planned: start)
        let blocked = PlanItem(title: Fixture.title, planned: start)
        let edge = PlanDependency(predecessorID: prerequisite.id, successorID: blocked.id)
        var visible = filter
        visible.hideUnavailable = true
        let report = try WeekReflection(items: [prerequisite, blocked], preferences: .init(), filter: visible,
                                        dependencies: [edge], now: start)
        #expect(report.planned == Fixture.one && report.open == Fixture.one)
        let empty = try WeekReflection(items: [], preferences: .init(), filter: filter, now: next)
        #expect(empty.empty && empty.insights(for: .work).isEmpty)
        var malformed = done(planned: start, at: start)
        malformed.actualMinutes = .zero
        #expect(throws: (any Error).self) {
            try WeekReflection(items: [malformed], preferences: .init(), filter: filter, now: next)
        }
        #expect(throws: (any Error).self) {
            try WeekReflection(items: [], preferences: .init(), filter: filter, now: previous)
        }
    }

    @Test("跨周投入只归相交时段，旧累计不归周，只有未完成未排期任务也可复盘")
    func effortWithoutSchedule() throws {
        var task = PlanItem(title: Fixture.title, status: .doing, actualMinutes: Fixture.actual)
        let span = PlanWorkSpan(start: start.addingTimeInterval(-TimeInterval(Fixture.before)),
                                end: start.addingTimeInterval(TimeInterval(Fixture.after)))
        try task.recordWork(.init(kind: .focus, spans: [span]))
        let report = try WeekReflection(items: [task], preferences: .init(), filter: filter, now: next)
        #expect(!report.empty && report.planned == .zero && report.completed == .zero)
        #expect(report.effortSeconds == Fixture.after && report.effortCount == Fixture.one)
        #expect(report.summary(for: .everyday).contains(report.effortSummary))
        #expect(!report.summary(for: .everyday).contains(task.title))
        let prior = try WeekReflection(items: [task], preferences: .init(), filter: .init(focus: previous), now: next)
        #expect(prior.effortSeconds == Fixture.before)
        let atBoundary = try WeekReflection(items: [task], preferences: .init(), filter: filter, now: start)
        #expect(atBoundary.empty && atBoundary.effortSeconds == .zero)
    }

    @Test("首段在上周，本周另一段完成仍计一项，按秒比较累计而非重复累加")
    func completedLaterPart() throws {
        var task = PlanItem(title: Fixture.title, status: .done, completed: start, estimatedMinutes: Fixture.estimate)
        try task.setScheduleParts([
            .init(day: previous, clock: Fixture.clock, minutes: Fixture.part),
            .init(day: start, clock: Fixture.clock, minutes: Fixture.part)
        ])
        try task.recordWork(.init(kind: .manual, spans: [
            .init(start: start.addingTimeInterval(-TimeInterval(Fixture.before)), end: start)
        ]))
        let report = try WeekReflection(items: [task], preferences: .init(), filter: filter, now: next)
        #expect(report.planned == Fixture.one && report.finished == Fixture.one && report.crossWeek == .zero)
        #expect(report.actualSeconds == Fixture.before && report.effortSeconds == .zero)
        #expect(report.comparison.contains(PlanWorkFormat.duration(Fixture.before)))
    }
}
