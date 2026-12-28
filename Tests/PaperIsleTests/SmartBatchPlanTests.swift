import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("批量智能排期")
struct SmartBatchPlanTests {
    private enum Fixture {
        static let monday = "2026-12-28"
        static let morning = 9
        static let next = WeekPolicy.next
        static let midday = 12
        static let hour = PlanClock.minutesPerHour
        static let half = PlanCapacitySettings.defaultBlock
        static let remote = "test-remote"
        static let title = "课程练习"
        static let hiddenTitle = "日程名称不得进入批量预览"
    }

    private let day: Date
    private let version = UUID()
    private let task = PlanItem(title: Fixture.title, estimatedMinutes: Fixture.hour)

    init() throws { day = try WeekPolicy.decode(Fixture.monday) }

    private func at(_ hour: Int, offset: Int = .zero, minute: Int = .zero) throws -> Date {
        let date = try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: day))
        return try #require(PlanClock(hour: hour, minute: minute).exactDate(on: date))
    }

    private func home() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func preview(_ request: SmartBatchRequest, _ items: [PlanItem], in folder: URL,
                         now: Date? = nil, preferences: PlanPreferences = .init(),
                         catalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [],
                         feed: CalendarBusyFeed.Result = .init(status: .ready), enabled: Bool = true,
                         weekends: Bool = false, options: [String: SmartSlotOptions] = [:]) throws -> SmartBatchPlan {
        try SmartBatchPlan(request: request, now: now ?? day, feed: feed, enabled: enabled, readable: enabled,
            items: items, catalog: catalog, preferences: preferences, dependencies: dependencies,
            archive: GanttLagArchive(home: folder), includeWeekends: weekends, projectOptions: options)
    }

    @Test("截止优先、隐藏项目、日历去重及同批次占用")
    func projectedOccupancy() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let start = Fixture.morning
        let other = PlanItem(title: "整理资料", planned: day, project: try .local("其他项目"),
                             plannedClock: .init(hour: start, minute: .zero), estimatedMinutes: Fixture.hour)
        let urgent = PlanItem(title: "准备会议", due: try at(Fixture.midday), estimatedMinutes: Fixture.hour)
        let busy = CalendarBusySpan(start: try at(start + 1), end: try at(start + 2),
                                    isAllDay: false, title: Fixture.hiddenTitle)
        let feed = CalendarBusyFeed.Result(status: .ready, spans: [
            busy, busy, .init(start: day, end: try at(.zero, offset: Fixture.next), isAllDay: true),
            .init(start: try at(start + 2), end: try at(Fixture.midday), isAllDay: false, displayOnly: true)
        ])
        let request = SmartBatchRequest(day: day, version: version, selected: [task.id, urgent.id])
        let result = try preview(request, [task, other, urgent], in: folder, feed: feed)
        let fresh = try preview(request, [other, urgent, task], in: folder, feed: feed)
        let updates = try result.updates(refreshed: fresh, now: day)
        let expected = try [at(start + 2), at(Fixture.midday)]
        #expect(result.count == 2 && updates.map(\.id) == [urgent.id, task.id])
        #expect(result.rows.compactMap { $0.slots.first?.start } == expected)
        let summary = try #require(result.days.first)
        #expect(summary.before.scheduledMinutes == Fixture.hour)
        #expect(summary.after.scheduledMinutes == Fixture.hour * 3)
        #expect(summary.after.meetingMinutes == Fixture.hour)
        #expect(!String(describing: result).contains(Fixture.hiddenTitle))
    }

    @Test("未排入、已固定和已分段的任务保留原占用")
    func keepFailedRows() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let start = Fixture.morning
        let blocked = PlanItem(title: "已到截止", planned: day, due: try at(start),
                               plannedClock: .init(hour: start, minute: .zero), estimatedMinutes: Fixture.hour)
        let pinned = PlanItem(title: "固定安排", planned: day, plannedClock: .init(hour: start + 1, minute: .zero),
                              estimatedMinutes: Fixture.hour, schedulePinned: true)
        var parts = PlanItem(title: "已分段")
        try parts.setScheduleParts([.init(day: day, clock: .init(hour: start + 2, minute: .zero), minutes: Fixture.hour)])
        let items = [task, blocked, pinned, parts]
        let request = SmartBatchRequest(day: day, version: version, selected: Set(items.map(\.id)))
        let result = try preview(request, items, in: folder)
        let fresh = try preview(request, items, in: folder)
        let updates = try result.updates(refreshed: fresh, now: day)
        #expect(updates.map(\.id) == [task.id])
        #expect(result.rows.filter { $0.reason != nil && $0.slots.isEmpty }.count == 3)
        #expect(updates.first?.plannedClock?.hour == Fixture.midday)
        #expect(result.days.first?.after.scheduledCount == items.count)
    }

    @Test("明确的本次时长只改变预约，原估时、实际用时、笔记定位均保持")
    func explicitReservation() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        var note = PlanItem(title: Fixture.title, origin: .markdown, status: .doing,
                            key: .init(library: UUID(), document: UUID()),
                            markdown: .init(line: 1, text: Fixture.title, heading: nil), estimatedMinutes: Fixture.hour)
        try note.recordWork(.init(kind: .manual, spans: [.init(start: day, end: try at(1))]))
        let request = SmartBatchRequest(day: day, version: version, selected: [note.id], minutes: [note.id: Fixture.half])
        let plan = try preview(request, [note], in: folder)
        let fresh = try preview(request, [note], in: folder)
        let changes = try plan.updates(refreshed: fresh, now: day)
        let saved = try #require(changes.first)
        #expect(saved.estimatedMinutes == note.estimatedMinutes && saved.scheduledPartMinutes == Fixture.half)
        #expect(saved.actualMinutes == Fixture.hour && saved.workLog == note.workLog)
        #expect(saved.status == note.status && saved.markdown == note.markdown && saved.key == note.key)
        #expect(plan.days.first?.after.scheduledMinutes == Fixture.half)
        #expect(plan.rows.first?.minutes == Fixture.half)
    }

    @Test("跨天拆分只计各自分钟，未估时采用预留时长但不回写")
    func splitAndDefault() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = PlanCapacitySettings(dailyWorkMinutes: Fixture.hour,
            workdayStart: .init(hour: Fixture.morning, minute: .zero),
            workdayEnd: .init(hour: Fixture.morning + Fixture.next, minute: .zero))
        let prefs = PlanPreferences(capacitySettings: settings)
        let study = PlanItem(title: Fixture.title, estimatedMinutes: Fixture.hour * 2)
        let short = PlanItem(title: "复习")
        let items = [short, study]
        let request = SmartBatchRequest(day: day, version: version, selected: [study.id, short.id])
        let plan = try preview(request, items, in: folder, preferences: prefs)
        let fresh = try preview(request, items, in: folder, preferences: prefs)
        let changes = try plan.updates(refreshed: fresh, now: day)
        let parts = try #require(changes.first?.scheduleParts)
        #expect(changes.map(\.id) == [study.id, short.id])
        #expect(parts.map(\.minutes) == [Fixture.hour, Fixture.hour])
        #expect(plan.days.prefix(2).allSatisfy { $0.after.scheduledCount == 1 && $0.after.scheduledMinutes == Fixture.hour })
        #expect(plan.rows.last?.usedDefault == true && changes.last?.estimatedMinutes == nil)
        let thirdDay = try at(.zero, offset: 2)
        let third = try #require(plan.days.first { $0.date == thirdDay })
        #expect(changes.last?.planned == thirdDay)
        #expect(third.after.scheduledMinutes == settings.defaultBlockMinutes)
        #expect(third.after.unestimatedCount == 1)
    }

    @Test("显式短预约在精确截止前按真实时长搜索，普通单段仍按网格最短时间")
    func exactShortReservation() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let minutes = 10
        let deadline = try at(Fixture.morning, minute: minutes)
        for estimate in [Fixture.hour, minutes, nil] {
            let item = PlanItem(title: Fixture.title, due: deadline, estimatedMinutes: estimate)
            let request = SmartBatchRequest(day: day, version: version, selected: [item.id], minutes: [item.id: minutes])
            let plan = try preview(request, [item], in: folder)
            let refresh = try preview(request, [item], in: folder)
            let changes = try plan.updates(refreshed: refresh, now: day)
            let saved = try #require(changes.first)
            #expect(saved.scheduledPartMinutes == minutes && saved.estimatedMinutes == estimate)
            #expect(plan.rows.first?.slots.first?.end == deadline)
            #expect(plan.days.first?.after.scheduledMinutes == minutes)
            let ordinary = SmartBatchRequest(day: day, version: version, selected: [item.id])
            #expect(try preview(ordinary, [item], in: folder).count == .zero)
        }
    }

    @Test("未解除依赖的已排任务仍占用每日额度，预览与推荐口径一致")
    func blockedCapacity() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = PlanItem(title: "前置练习")
        let blocked = PlanItem(title: "等待前置", planned: day, estimatedMinutes: Fixture.hour)
        let study = PlanItem(title: Fixture.title, due: day, estimatedMinutes: Fixture.hour)
        let request = SmartBatchRequest(day: day, version: version, selected: [study.id])
        let rule = PlanDependency(predecessorID: first.id, successorID: blocked.id)
        let prefs = PlanPreferences(capacitySettings: .init(dailyWorkMinutes: Fixture.hour))
        let plan = try preview(request, [first, blocked, study], in: folder, preferences: prefs, dependencies: [rule])
        let summary = try #require(plan.days.first)
        #expect(plan.count == .zero && plan.rows.first?.reason != nil)
        #expect(summary.before == summary.after && summary.after.scheduledMinutes == Fixture.hour)
        #expect(summary.after.scheduledMinutes == summary.after.availableMinutes)
    }

    @Test("只计算已勾选项，按四象限优先级排序，件数超限不占位")
    func priorityAndCapacity() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tag = try PlanFacet.local("优先")
        let first = PlanItem(title: "交付", tags: [tag], estimatedMinutes: Fixture.half)
        let prefs = PlanPreferences(capacitySettings: .init(mode: .count, dailyCountLimit: 1),
                                    quadrantConfig: .init(tagIDs: [.q1: tag.id]))
        let items = [task, first]
        var request = SmartBatchRequest(day: day, version: version, selected: [task.id, first.id],
                                        endExclusive: try at(.zero, offset: Fixture.next))
        let result = try preview(request, items, in: folder, preferences: prefs)
        #expect(result.rows.first?.id == first.id && result.count == 1)
        #expect(result.days.count == 1 && result.days.first?.after.scheduledCount == 1)
        request.minutes = [task.id: Fixture.half]
        let changed = try preview(request, items, in: folder, preferences: prefs)
        #expect(throws: Problem.self) { try result.updates(refreshed: changed, now: day) }
        let only = SmartBatchRequest(day: day, version: version, selected: [task.id])
        let selected = try preview(only, items, in: folder, preferences: prefs)
        #expect(selected.rows.map(\.id) == [task.id])
    }

    @Test("前置任务仅排期不能解锁后续任务")
    func unfinishedPredecessor() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let prereq = PlanItem(title: "完成前置练习", estimatedMinutes: Fixture.hour)
        let dependencies = [PlanDependency(predecessorID: prereq.id, successorID: task.id)]
        let request = SmartBatchRequest(day: day, version: version, selected: [task.id, prereq.id])
        let plan = try preview(request, [prereq, task], in: folder, dependencies: dependencies)
        #expect(plan.count == 1)
        #expect(plan.rows.first { $0.id == task.id }?.reason != nil)
        #expect(plan.rows.first { $0.id == prereq.id }?.reason == nil)
    }

    @Test("按项目复用分段和时段偏好，未估时回退为连续，确认前复核偏好")
    func rememberedOptions() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try PlanFacet.local("练习")
        let study = PlanItem(title: Fixture.title, project: project, estimatedMinutes: Fixture.hour * 2)
        let review = PlanItem(title: "复习", project: project)
        let prefs = SmartSlotOptions(mode: .split, period: .afternoon, minimumMinutes: Fixture.half)
        let options = [project.id: prefs]
        let request = SmartBatchRequest(day: day, version: version, selected: [study.id, review.id],
                                        minutes: [study.id: Fixture.hour])
        let items = [study, review]
        let result = try preview(request, items, in: folder, options: options)
        let fresh = try preview(request, items, in: folder, options: options)
        let changes = try result.updates(refreshed: fresh, now: day)
        let parts = try #require(changes.first?.scheduleParts)
        #expect(parts.map(\.minutes) == [Fixture.half, Fixture.half])
        #expect(changes.first?.estimatedMinutes == study.estimatedMinutes)
        #expect(result.rows.flatMap(\.slots).allSatisfy { prefs.period.contains($0) })
        #expect(changes.last?.id == review.id && changes.last?.scheduleParts == nil)
        var changed = prefs
        changed.mode = .continuous
        let different = try preview(request, items, in: folder, options: [project.id: changed])
        #expect(throws: Problem.self) { try result.updates(refreshed: different, now: day) }
        changed.minimumMinutes = Int.max
        #expect(throws: Problem.self) { try preview(request, items, in: folder, options: [project.id: changed]) }
        #expect(throws: Problem.self) { try preview(request, items, in: folder, options: [Fixture.remote: prefs]) }
    }

    @Test("OmniFocus 沿用外部估时与执行实例，仅产生本机时间，重复任务不安排")
    func remote() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = Fixture.remote
        let item = PlanItem(title: Fixture.title, origin: .omniFocus, remoteID: key)
        let request = SmartBatchRequest(day: day, version: version, selected: [item.id])
        var catalog = OmniCatalog(folders: [], projects: [], taskIDs: [key], parents: [:], tags: [],
                                  plannedDates: [:], displayOnly: [],
                                  completionStates: [key: .init(repeating: false, past: false, modified: nil)],
                                  taskMeta: [key: .init(estimatedMinutes: Fixture.hour)])
        let plan = try preview(request, [item], in: folder, catalog: catalog)
        let fresh = try preview(request, [item], in: folder, catalog: catalog)
        let changes = try plan.updates(refreshed: fresh, now: day)
        let result = try #require(changes.first)
        #expect(plan.rows.first?.minutes == Fixture.hour && result.estimatedMinutes == nil)
        #expect(result.reviewIdentity == item.reviewIdentity && result.remotePlan == item.remotePlan)
        #expect(result.plannedClock != nil && result.scheduleParts == nil)
        catalog.completionStates = [key: .init(repeating: true, past: false, modified: nil)]
        let changed = try preview(request, [item], in: folder, catalog: catalog)
        #expect(changed.count == .zero && changed.rows.first?.reason != nil)
        #expect(throws: Problem.self) { try plan.updates(refreshed: changed, now: day) }
    }

    @Test("日历变化、权限丢失、过期、无效请求均不提交")
    func recheckAndValidation() throws {
        let folder = try home()
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = SmartBatchRequest(day: day, version: version, selected: [task.id])
        let plan = try preview(request, [task], in: folder)
        let changed = CalendarBusyFeed.Result(status: .ready, spans: [
            .init(start: try at(Fixture.morning), end: try at(Fixture.midday), isAllDay: false)
        ])
        let refresh = try preview(request, [task], in: folder, feed: changed)
        #expect(throws: Problem.self) { try plan.updates(refreshed: refresh, now: day) }
        #expect(throws: Problem.self) { try plan.updates(refreshed: plan, now: at(Fixture.midday)) }
        for status in [CalendarBusyFeed.Status.denied, .partial, .missing, .interrupted, .off] {
            #expect(throws: Problem.self) { try preview(request, [task], in: folder, feed: .init(status: status)) }
        }
        let offline = try preview(request, [task], in: folder, feed: changed, enabled: false)
        #expect(!offline.usedCalendar && offline.rows == plan.rows)
        #expect(throws: Problem.self) { try preview(request, [task, task], in: folder) }
        #expect(throws: Problem.self) { try preview(request, [], in: folder) }
        let empty = SmartBatchRequest(day: day, version: version, selected: [])
        #expect(throws: Problem.self) { try empty.range(now: day) }
        let ids = Set((.zero...SmartBatchRequest.maximumCount).map { _ in UUID() })
        let tooMany = SmartBatchRequest(day: day, version: version, selected: ids)
        #expect(throws: Problem.self) { try tooMany.range(now: day) }
        for minutes in [Int.min, .zero, Fixture.hour + 1, Int.max] {
            var bad = request
            bad.minutes = [task.id: minutes]
            #expect(throws: Problem.self) { try preview(bad, [task], in: folder) }
        }
        let malformed = CalendarBusyFeed.Result(status: .ready, spans: [.init(start: day, end: day, isAllDay: false)])
        #expect(throws: Problem.self) { try preview(request, [task], in: folder, feed: malformed) }
    }
}
