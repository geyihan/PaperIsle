import AppKit
import Foundation
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("项目每周投入与批量排序")
struct ProjectWeeklyGoalsTests {
    private enum F {
        static let monday = "2026-12-28", study = "系统练习", other = "整理文档", archive = "旧项目"
        static let morning = 9, noon = 12, evening = 18, late = 23
        static let dayAfter = 1, sunday = 6
        static let goal = 120, session = 40, reserved = 50, gap = 30, small = 10, one = 1
        static let rate = "33%", covered = "100%", over = "125%", minutes = PlanWorkPolicy.secondsPerMinute
        static let invalid = ["", " ", "0", "-12", "+12", "３", "3.5", "2h", " 30", "10081", "9999999999"]
        static let malformedID = "bad id"
        static let taskNote = "已阅读第一节"
        static let widths: [CGFloat] = [410, 640]
        static let repetitions = 12
    }

    private let start: Date
    private let study: PlanFacet
    private let other: PlanFacet
    private let preferences: PlanPreferences

    init() throws {
        start = try WeekPolicy.decode(F.monday)
        study = try PlanFacet.local(F.study)
        other = try PlanFacet.local(F.other)
        preferences = .init(weeklyProjectGoals: [study.id: F.goal])
    }

    private func day(_ offset: Int) throws -> Date {
        try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: start))
    }

    private func time(_ hour: Int, offset: Int = .zero, minute: Int = .zero) throws -> Date {
        let date = try day(offset)
        return try #require(PlanClock(hour: hour, minute: minute).exactDate(on: date))
    }

    private func summary(_ items: [PlanItem], week: Date? = nil, now: Date? = nil) throws -> [ProjectWeeklyGoals.Row] {
        try ProjectWeeklyGoals(items: items, preferences: preferences, catalog: nil,
                               groups: .init(items: items, catalog: nil), start: week ?? start,
                               now: now ?? time(F.noon)).rows
    }

    @Test("正整数范围、项目标识、空字典和项目数上限")
    func validation() throws {
        for raw in F.invalid {
            #expect(throws: Problem.self) { try ProjectWeeklyGoals.parse(raw) }
        }
        for value in [ProjectWeeklyGoals.minuteRange.lowerBound, ProjectWeeklyGoals.minuteRange.upperBound] {
            #expect(try ProjectWeeklyGoals.parse(String(value)) == value)
        }
        let over = Dictionary(uniqueKeysWithValues: (.zero...PlanPolicy.maxPreferences).map { (String($0), F.goal) })
        for value in [[:], [F.malformedID: F.goal], [study.id: .zero], [study.id: Int.max], over] {
            #expect(throws: Problem.self) { try PlanPreferences(weeklyProjectGoals: value).validate() }
        }
        try PlanPreferences().validate()
        let item = PlanItem(title: F.study, project: study)
        #expect(throws: Problem.self) { try summary([item, item]) }
        #expect(throws: Problem.self) { try summary([item], week: day(F.dayAfter)) }
    }

    @MainActor
    @Test("周目标跨分钟重算预约和缺口，编辑依据仅在版本或范围变化时失效")
    func minuteRefresh() throws {
        typealias Panel = ProjectWeeklyGoalPanel
        let query = Panel.Query(version: UUID(), start: start, omniEnabled: false, zone: .current)
        let begin = try time(F.noon)
        let previous = begin.addingTimeInterval(-TimeInterval(F.minutes))
        let earlier = Panel.Refresh(query: query, at: previous)
        let later = Panel.Refresh(query: query, at: begin)
        #expect(earlier == Panel.Refresh(query: query, at: begin.addingTimeInterval(-TimeInterval(F.one))))
        #expect(earlier != later && earlier.query == later.query)
        let revised = Panel.Query(version: UUID(), start: start, omniEnabled: false, zone: .current)
        let switched = Panel.Query(version: query.version, start: start, omniEnabled: true, zone: .current)
        #expect(later.query != revised && later.query != switched)
        let item = PlanItem(title: F.study, planned: start, project: study,
                            plannedClock: .init(hour: F.noon, minute: .zero), estimatedMinutes: F.goal)
        let before = try #require(summary([item], now: earlier.minute).first)
        let current = try #require(summary([item], now: later.minute).first)
        #expect(before.futureMinutes == F.goal && before.gapMinutes == .zero && !before.boost)
        #expect(current.futureMinutes == .zero && current.gapMinutes == F.goal && current.boost)
        #expect(before.actualSeconds == .zero && current.actualSeconds == .zero)
    }

    @Test("实际投入只归当周，已过分段与首段镜像都不抵扣目标")
    func splitsAndRates() throws {
        var task = PlanItem(title: F.study, project: study, estimatedMinutes: F.goal)
        let clock = PlanClock(hour: F.morning, minute: .zero)
        try task.setScheduleParts([.init(day: start, clock: clock, minutes: F.session),
                                   .init(day: day(F.dayAfter), clock: clock, minutes: F.reserved),
                                   .init(day: day(PlanPolicy.weekDays), clock: clock, minutes: F.small)])
        try task.recordWork(.init(kind: .manual, spans: [
            .init(start: time(F.morning), end: time(F.morning, minute: F.session))
        ]))
        let extra = PlanItem(title: F.archive, project: study, actualMinutes: F.goal)
        let unscheduled = PlanItem(title: F.other, project: other)
        let rows = try summary([extra, unscheduled, task])
        let goal = try #require(rows.first)
        #expect(goal.id == study.id && goal.actualSeconds == F.session * F.minutes)
        #expect(goal.futureMinutes == F.reserved && goal.gapMinutes == F.gap && goal.rate == F.rate)
        #expect(!goal.boost && rows.last?.gapMinutes == nil && rows.last?.boost == false)
        let next = try #require(summary([task], week: day(PlanPolicy.weekDays)).first)
        #expect(next.actualSeconds == .zero && next.futureMinutes == F.small)
        let active = try #require(summary([task], now: time(F.morning, offset: F.dayAfter)).first)
        #expect(active.futureMinutes == .zero && active.gapMinutes == F.goal - F.session)
        task.status = .done
        task.completed = try time(F.noon)
        let done = try #require(summary([task]).first)
        #expect(done.futureMinutes == .zero && done.actualSeconds == F.session * F.minutes)
    }

    @Test("跨周用时和预约分别裁剪，过量投入仍显示实际达成率")
    func clipping() throws {
        var task = PlanItem(title: F.study, project: study)
        let begin = start.addingTimeInterval(-TimeInterval(F.gap * F.minutes))
        let end = start.addingTimeInterval(TimeInterval(F.goal * F.minutes))
        try task.recordWork(.init(kind: .manual, spans: [.init(start: begin, end: end)]))
        let crossing = PlanItem(title: F.archive, planned: try day(F.sunday), project: study,
                                plannedClock: .init(hour: F.late, minute: F.gap), estimatedMinutes: F.reserved)
        let first = try #require(summary([task, crossing]).first)
        #expect(first.actualSeconds == F.goal * F.minutes && first.rate == F.covered)
        #expect(first.gapMinutes == .zero && first.futureMinutes == F.gap && !first.boost)
        let following = try #require(summary([task, crossing], week: day(PlanPolicy.weekDays)).first)
        #expect(following.futureMinutes == F.reserved - F.gap)
        let earlier = try #require(WeekPolicy.shift(start, by: WeekPolicy.prior))
        let previous = try #require(summary([task], week: earlier).first)
        #expect(previous.actualSeconds == F.gap * F.minutes)
        let clipped = try #require(summary([task], now: end.addingTimeInterval(-TimeInterval(F.one))).first)
        #expect(clipped.gapMinutes == F.one && clipped.rate != F.covered)
        try task.recordWork(.init(kind: .manual, spans: [
            .init(start: end, end: end.addingTimeInterval(TimeInterval(F.gap * F.minutes)))
        ]))
        let above = try #require(summary([task]).first)
        #expect(above.rate == F.over && above.gapMinutes == .zero)
    }

    @Test("上级汇总、取消任务、无估时、里程碑不占未来额度，日期预约只算一次")
    func excludedReservations() throws {
        let tomorrow = try day(F.dayAfter)
        let parent = PlanItem(title: F.study, planned: tomorrow, project: study, estimatedMinutes: F.goal)
        let child = PlanItem(title: F.other, planned: tomorrow, project: study,
                             localParentID: parent.id, estimatedMinutes: F.gap)
        let cancelled = PlanItem(title: F.archive, status: .cancelled, planned: tomorrow,
                                 project: study, estimatedMinutes: F.goal)
        let unknown = PlanItem(title: F.archive, planned: tomorrow, project: study)
        let milestone = PlanItem(title: F.archive, planned: tomorrow, project: study,
                                 estimatedMinutes: F.session, milestone: true)
        let value = try #require(summary([parent, child, cancelled, unknown, milestone]).first)
        #expect(value.futureMinutes == F.gap && value.boost)
    }

    @Test("批量同级排序考虑未投入目标，截止更早、近期投入、已排足量均保持原优先级")
    func order() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let short = PlanItem(title: F.study, project: study, estimatedMinutes: F.small)
        let long = PlanItem(title: F.other, project: other, estimatedMinutes: F.session)
        let request = SmartBatchRequest(day: start, version: UUID(), selected: [short.id, long.id])
        func first(_ items: [PlanItem], using prefs: PlanPreferences) throws -> UUID? {
            try SmartBatchPlan(request: request, now: start, feed: .init(status: .off),
                enabled: false, readable: false, items: items, catalog: nil, preferences: prefs,
                dependencies: [], archive: GanttLagArchive(home: home)).rows.first?.id
        }
        #expect(try first([short, long], using: .init()) == long.id)
        #expect(try first([long, short], using: preferences) == short.id)
        var urgent = long
        urgent.due = try time(F.evening)
        #expect(try first([short, urgent], using: preferences) == urgent.id)
        let covered = PlanItem(title: F.archive, planned: try day(F.dayAfter), project: study, estimatedMinutes: F.goal)
        #expect(try first([short, long, covered], using: preferences) == long.id)
        var logged = PlanItem(title: F.archive, project: study)
        try logged.recordWork(.init(kind: .manual, spans: [
            .init(start: start.addingTimeInterval(-TimeInterval(F.small * F.minutes)), end: start)
        ]))
        #expect(try first([short, long, logged], using: preferences) == long.id)
    }

    @Test("按当前筛选显示目标，零活动仍可见，复制摘要不带目标或项目名")
    func review() throws {
        let task = PlanItem(title: F.study, project: study)
        let another = PlanItem(title: F.other, planned: start, project: other)
        var prefs = PlanPreferences(group: .project, weeklyProjectGoals: [study.id: F.goal, other.id: F.goal])
        let filter = PlanFilter(scope: .week, focus: start, selected: [study.id])
        let value = try WeekReflection(items: [task, another], preferences: prefs, filter: filter, now: time(F.noon))
        #expect(value.analysis.weeklyGoals.map(\.id) == [study.id])
        #expect(value.analysis.weeklyGoals.first?.gapMinutes == F.goal)
        prefs.weeklyProjectGoals = nil
        let before = try WeekReflection(items: [task, another], preferences: prefs, filter: filter, now: time(F.noon))
        #expect(before.analysis.summary == value.analysis.summary && before.analysis.weeklyGoals.isEmpty)
    }

    @Test("本机项目仅余取消任务仍保留整周目标，筛选其它项目时不带出该目标")
    func cancelledOnly() throws {
        let task = PlanItem(title: F.study, status: .cancelled, planned: start, project: study,
                            estimatedMinutes: F.session)
        let another = PlanItem(title: F.other, planned: start, project: other)
        let prefs = PlanPreferences(group: .project, weeklyProjectGoals: [study.id: F.goal])
        var filter = PlanFilter(scope: .week, focus: start)
        let report = try WeekReflection(items: [task, another], preferences: prefs, filter: filter, now: time(F.noon))
        #expect(report.analysis.weeklyGoals.map(\.id) == [study.id])
        #expect(report.analysis.weeklyGoals.first?.gapMinutes == F.goal)
        filter.selected = [other.id]
        let narrow = try WeekReflection(items: [task, another], preferences: prefs, filter: filter, now: time(F.noon))
        #expect(narrow.analysis.weeklyGoals.isEmpty)
    }

    @Test("同一项目的本机与 Markdown 任务合并，重复标题不串项，文字进展不计时")
    func mixedSources() throws {
        let local = PlanItem(title: F.study, project: study)
        let progress = try PlanProgressRequest(item: local, version: UUID()).applying(
            summary: F.taskNote, next: "", session: nil, editing: nil, now: time(F.morning))
        let markdown = PlanItem(title: F.study, origin: .markdown, planned: try day(F.dayAfter),
                                key: .init(library: UUID(), document: UUID()), project: study,
                                markdown: .init(line: F.one, text: F.study, heading: nil), estimatedMinutes: F.small)
        let nameOnly = PlanItem(title: F.study, planned: try day(F.dayAfter), project: other, estimatedMinutes: F.goal)
        let row = try #require(summary([progress, markdown, nameOnly]).first)
        #expect(row.actualSeconds == .zero && row.futureMinutes == F.small && row.boost)
    }

    @MainActor
    @Test("窄周复盘及常规宽度下可绘制长名称和超额达成率")
    func display() throws {
        _ = NSApplication.shared
        let project = try PlanFacet.local(String(repeating: F.study, count: F.repetitions))
        var course = PlanItem(title: F.study, project: study)
        try course.recordWork(.init(kind: .manual, spans: [.init(start: time(F.morning), end: time(F.noon))]))
        let tasks = [course, PlanItem(title: F.other, project: project)]
        let rows = try summary(tasks)
        for width in F.widths {
            let renderer = ImageRenderer(content: ProjectWeeklyGoalRows(rows: rows))
            renderer.proposedSize = .init(width: width, height: nil)
            let image = try #require(renderer.cgImage)
            #expect(image.height > .zero && CGFloat(image.width) <= width * renderer.scale)
        }
    }
}
