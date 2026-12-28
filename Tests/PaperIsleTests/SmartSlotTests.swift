import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("智能排期与确认复核")
struct SmartSlotTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let saturdayOffset = 5
        static let hour = PlanClock.minutesPerHour
        static let title = "课程练习"
        static let remoteID = "sample-action"
        static let privateTitle = "日历事件标题不应出现在候选中"
    }

    private let day: Date
    private let version = UUID()
    private let task = PlanItem(title: Sample.title, estimatedMinutes: Sample.hour)

    init() throws { day = try WeekPolicy.decode(Sample.monday) }

    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        return home
    }

    private func at(_ hour: Int, minute: Int = .zero, offset: Int = .zero) throws -> Date {
        let date = try #require(PlanPolicy.calendar.date(byAdding: .day, value: offset, to: day))
        return try #require(PlanClock(hour: hour, minute: minute).exactDate(on: date))
    }

    private func make(_ request: SmartSlotRequest, home: URL, others: [PlanItem] = [],
                      feed: CalendarBusyFeed.Result = .init(status: .ready),
                      enabled: Bool = true, readable: Bool = true,
                      settings: PlanCapacitySettings = .init(), catalog: OmniCatalog? = nil,
                      dependencies: [PlanDependency] = [], weekends: Bool = false) throws -> SmartSlotPlan {
        try SmartSlotPlan(request: request, now: day, feed: feed, enabled: enabled, readable: readable,
                          items: [request.item] + others, catalog: catalog,
                          preferences: .init(capacitySettings: settings), dependencies: dependencies,
                          archive: .init(home: home), includeWeekends: weekends)
    }

    @Test("自身旧时段不占容量，跨项目任务与去重后的会议各计一次")
    func sharedCapacity() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let study = PlanItem(title: Sample.title, planned: day, due: try at(12), project: try .local("学习"),
                             plannedClock: .init(hour: 11, minute: 30), estimatedMinutes: Sample.hour)
        let other = PlanItem(title: "校稿", planned: day, project: try .local("工作"),
                             plannedClock: .init(hour: 10, minute: .zero), estimatedMinutes: Sample.hour)
        let busy = CalendarBusySpan(start: try at(9), end: try at(10), isAllDay: false, title: Sample.privateTitle)
        let feed = CalendarBusyFeed.Result(status: .ready, spans: [
            busy, busy,
            .init(start: day, end: try at(.zero, offset: 1), isAllDay: true),
            .init(start: try at(11), end: try at(12), isAllDay: false, displayOnly: true)
        ])
        let plan = try make(.init(item: study, day: day, version: version), home: home, others: [other],
                            feed: feed, settings: .init(dailyWorkMinutes: Sample.hour * 3))
        let expected = DateInterval(start: try at(11), end: try at(12))
        #expect(plan.slots == [expected])
        #expect(!String(describing: plan).contains(Sample.privateTitle))
    }

    @Test("子任务未排期时父级占用时段和容量，已有独立排期时只计子项")
    func occupiedParent() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let parent = PlanItem(title: "阅读", planned: day, plannedClock: .init(hour: 9, minute: .zero),
                              estimatedMinutes: Sample.hour)
        var child = PlanItem(title: "第一章", localParentID: parent.id, estimatedMinutes: Sample.hour)
        let request = SmartSlotRequest(item: task, day: day, version: version)
        let original = try at(9), adjacent = try at(10), tomorrow = try at(9, offset: 1)
        let fixed = try make(request, home: home, others: [parent, child])
        #expect(fixed.slots.first?.start == adjacent)
        let full = try make(request, home: home, others: [parent, child], settings: .init(dailyWorkMinutes: Sample.hour))
        #expect(full.slots.first?.start == tomorrow)
        let firstChild = try make(.init(item: child, day: day, version: version), home: home, others: [parent],
                                  settings: .init(dailyWorkMinutes: Sample.hour))
        #expect(firstChild.slots.first?.start == original)
        child.planned = day
        child.plannedClock = parent.plannedClock
        let deduplicated = try make(request, home: home, others: [parent, child],
                                    settings: .init(dailyWorkMinutes: Sample.hour * 2))
        #expect(deduplicated.slots.first?.start == adjacent)
        let moved = try make(.init(item: child, day: day, version: version), home: home, others: [parent],
                             settings: .init(dailyWorkMinutes: Sample.hour))
        let first = try #require(moved.slots.first)
        #expect(PlanPolicy.calendar.isDate(first.start, inSameDayAs: day))
        #expect(first.start != original)
    }

    @Test("跨日任务首日的计划估时和后续摊分负荷各自受限，同一天不重复扣减")
    func spreadCapacity() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let days = 2
        let project = PlanItem(title: Sample.title, planned: day, estimatedMinutes: Sample.hour * days, durationDays: days)
        let request = SmartSlotRequest(item: task, day: day, version: version)
        let full = PlanCapacitySettings(dailyWorkMinutes: Sample.hour * days)
        let busy = DayCapacityEngine.summarize(days: [day], items: [project], catalog: nil, settings: full)
        #expect(busy[day]?.scheduledMinutes == full.dailyWorkMinutes)
        let tomorrow = try at(9, offset: 1)
        let next = try make(request, home: home, others: [project], settings: full)
        #expect(next.slots.first?.start == tomorrow)
        let plusOne = PlanCapacitySettings(dailyWorkMinutes: full.dailyWorkMinutes + Sample.hour)
        let open = try make(request, home: home, others: [project], settings: plusOne)
        let morning = try at(9)
        #expect(open.slots.first?.start == morning)
    }

    @Test("日负荷按自然日扣减会议，甘特空档仍只扣所设时段")
    func morningMeetingConsumesEveningBudget() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = PlanCapacitySettings(dailyWorkMinutes: Sample.hour * 2,
            workdayStart: .init(hour: 19, minute: .zero), workdayEnd: .init(hour: 22, minute: .zero))
        let morning = CalendarBusySpan(start: try at(9), end: try at(11), isAllDay: false)
        let feed = CalendarBusyFeed.Result(status: .ready, spans: [morning])
        let summary = DayCapacityEngine.summarize(days: [day], items: [], catalog: nil, settings: settings, busy: feed.spans)
        #expect(summary[day]?.availableMinutes == Int.zero)
        let today = try at(19), tomorrow = try at(19, offset: 1)
        let plan = try make(.init(item: task, day: day, version: version), home: home, feed: feed, settings: settings)
        #expect(plan.slots.first?.start == tomorrow)
        let gantt = try GanttSlotPlan(range: plan.range, now: day, settings: settings, feed: feed,
                                     enabled: true, readable: true, scheduled: [], catalog: nil)
        #expect(try gantt.slots(for: task).first?.start == today)
    }

    @Test("同一天可提供多个完整空档，改期不重复推荐原时刻")
    func sameDayAlternatives() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        var study = task
        study.due = try at(14)
        let feed = CalendarBusyFeed.Result(status: .ready, spans: [
            .init(start: try at(10), end: try at(11), isAllDay: false),
            .init(start: try at(12), end: try at(13), isAllDay: false)
        ])
        func slots(_ item: PlanItem) throws -> [DateInterval] {
            try make(.init(item: item, day: day, version: version), home: home, feed: feed).slots
        }
        let expected = try [9, 11, 13].map { DateInterval(start: try at($0), end: try at($0 + 1)) }
        #expect(try slots(study) == expected)
        study.planned = day
        study.plannedClock = PlanClock(hour: 9, minute: .zero)
        #expect(try slots(study) == Array(expected.dropFirst()))
        study.due = try at(11, minute: PlanClock.maxMinute)
        #expect(try slots(study).isEmpty)
    }

    @Test("关闭日历时仅使用计划，权限缺失或读取不全时拒绝生成")
    func incompleteCalendar() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let request = SmartSlotRequest(item: task, day: day, version: version)
        for status in [CalendarBusyFeed.Status.denied, .partial, .missing, .interrupted, .off] {
            #expect(throws: (any Error).self) { try make(request, home: home, feed: .init(status: status)) }
        }
        #expect(throws: (any Error).self) { try make(request, home: home, readable: false) }
        let local = try make(request, home: home, feed: .init(status: .off), enabled: false, readable: false)
        #expect(local.slots.count == GanttSlotPlan.resultLimit)
    }

    @Test("周末自主学习可选，按自然日截止的任务当天仍可排")
    func weekendStudy() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let saturday = try at(.zero, offset: Sample.saturdayOffset)
        let study = PlanItem(title: Sample.title, due: saturday)
        let settings = PlanCapacitySettings(workdayStart: .init(hour: 19, minute: .zero),
                                            workdayEnd: .init(hour: 21, minute: .zero))
        let request = SmartSlotRequest(item: study, day: saturday, version: version)
        #expect(try make(request, home: home, settings: settings).slots.isEmpty)
        let plan = try make(request, home: home, settings: settings, weekends: true)
        let start = try #require(settings.workdayStart.exactDate(on: saturday))
        let end = try #require(settings.workdayEnd.exactDate(on: saturday))
        #expect(plan.usedDefault && plan.minutes == settings.defaultBlockMinutes)
        #expect(plan.slots.first?.start == start)
        #expect(plan.slots.allSatisfy { $0.start >= start && $0.end <= end })
    }

    @Test("继承父任务截止，沿用自定义学习时段与默认估时")
    func eveningWindow() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let start = PlanClock(hour: 19, minute: 30)
        let settings = PlanCapacitySettings(workdayStart: start, workdayEnd: .init(hour: 22, minute: .zero))
        let parent = PlanItem(title: "个人学习", due: try at(20))
        let child = PlanItem(title: Sample.title, due: day, localParentID: parent.id)
        let request = SmartSlotRequest(item: child, day: day, version: version)
        let plan = try make(request, home: home, others: [parent], settings: settings)
        let expected = DateInterval(start: try at(start.hour, minute: start.minute), end: try at(20))
        #expect(plan.usedDefault && plan.slots == [expected])
        let changed = try make(request, home: home, others: [parent], settings: settings, weekends: true)
        #expect(throws: (any Error).self) { try plan.proposal(for: expected, refreshed: changed, now: day) }
    }

    @Test("前置完成次日才可排，避开已排后续任务所在日")
    func dependencyBounds() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        var first = PlanItem(title: "阅读")
        let last = PlanItem(title: "复习", planned: try at(.zero, offset: 2))
        let dependencies = [
            PlanDependency(predecessorID: first.id, successorID: task.id),
            PlanDependency(predecessorID: task.id, successorID: last.id)
        ]
        let request = SmartSlotRequest(item: task, day: day, version: version)
        #expect(throws: (any Error).self) {
            try make(request, home: home, others: [first, last], dependencies: dependencies)
        }
        first.status = .done
        first.completed = day
        let slots = try make(request, home: home, others: [first, last], dependencies: dependencies).slots
        let tomorrow = try at(.zero, offset: 1)
        #expect(!slots.isEmpty)
        #expect(slots.allSatisfy { PlanPolicy.calendar.isDate($0.start, inSameDayAs: tomorrow) })
    }

    @Test("确认时重查同一时段，拒绝被占用、已过期或未展示的候选")
    func confirmation() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let after = PlanClock(hour: 11, minute: 30)
        let minutes = Sample.hour + PlanCapacitySettings.defaultBlock
        let request = SmartSlotRequest(item: task, day: day, version: version, minutes: minutes, after: after)
        let plan = try make(request, home: home)
        let slot = try #require(plan.slots.first)
        let anchor = try #require(after.exactDate(on: day))
        #expect(slot.start >= anchor)
        #expect(slot.duration == Double(minutes) * GanttSlotPlan.secondsPerMinute)
        let fresh = try make(request, home: home)
        let change = try plan.proposal(for: slot, refreshed: fresh, now: day)
        #expect(change.item == task && change.version == version)
        #expect(change.targetDay == day && change.targetClock == PlanClock(date: slot.start))
        #expect(change.targetEstimatedMinutes == minutes)
        let busy = CalendarBusySpan(start: slot.start, end: slot.end, isAllDay: false)
        let updated = try make(request, home: home, feed: .init(status: .ready, spans: [busy]))
        #expect(throws: (any Error).self) { try plan.proposal(for: slot, refreshed: updated, now: day) }
        let revised = try make(.init(item: task, day: day, version: UUID(), minutes: minutes, after: after), home: home)
        #expect(throws: (any Error).self) { try plan.proposal(for: slot, refreshed: revised, now: day) }
        #expect(throws: (any Error).self) { try plan.proposal(for: slot, refreshed: fresh, now: slot.end) }
        let forged = DateInterval(start: slot.start, end: slot.end.addingTimeInterval(GanttSlotPlan.secondsPerMinute))
        #expect(throws: (any Error).self) { try plan.proposal(for: forged, refreshed: fresh, now: day) }
    }

    @Test("Markdown 保留原文定位，OmniFocus 采用同步估时并拒绝重复实例")
    func externalSources() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let note = PlanItem(title: Sample.title, origin: .markdown, key: .init(library: UUID(), document: UUID()),
                            markdown: .init(line: 1, text: Sample.title, heading: nil), estimatedMinutes: Sample.hour)
        let request = SmartSlotRequest(item: note, day: day, version: version)
        let preview = try make(request, home: home)
        let slot = try #require(preview.slots.first)
        let change = try preview.proposal(for: slot, refreshed: make(request, home: home), now: day)
        #expect(change.item == note)

        let key = Sample.remoteID
        let remote = PlanItem(title: Sample.title, origin: .omniFocus, remoteID: key)
        let remoteRequest = SmartSlotRequest(item: remote, day: day, version: version)
        var catalog = OmniCatalog(folders: [], projects: [], taskIDs: [key], parents: [:], tags: [],
                                  plannedDates: [:], displayOnly: [],
                                  completionStates: [key: .init(repeating: false, past: false, modified: nil)],
                                  taskMeta: [key: .init(estimatedMinutes: Sample.hour)])
        let initial = try make(remoteRequest, home: home, catalog: catalog)
        let start = try #require(initial.slots.first)
        #expect(start.duration == Double(Sample.hour) * GanttSlotPlan.secondsPerMinute)
        let shorter = SmartSlotRequest(item: remote, day: day, version: version, minutes: PlanCapacitySettings.defaultBlock)
        let resized = try make(shorter, home: home, catalog: catalog)
        #expect(resized.slots.first?.duration == start.duration)
        let proposal = try resized.proposal(for: start, refreshed: make(shorter, home: home, catalog: catalog), now: day)
        #expect(proposal.targetEstimatedMinutes == shorter.minutes)
        var midnight = remote
        midnight.due = day
        let exact = SmartSlotRequest(item: midnight, day: day, version: version)
        #expect(try make(exact, home: home, catalog: catalog).slots.isEmpty)
        catalog.completionStates = [key: .init(repeating: true, past: false, modified: nil)]
        #expect(throws: (any Error).self) { try make(remoteRequest, home: home, catalog: catalog) }
    }

    @Test("拒绝非法入参、不可排的任务与父任务")
    func validation() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        for minutes in [Int.min, .zero, Int.max] {
            #expect(throws: (any Error).self) {
                try make(.init(item: task, day: day, version: version, minutes: minutes), home: home)
            }
        }
        let badClock = PlanClock(hour: Int.max, minute: .zero)
        #expect(throws: (any Error).self) {
            try make(.init(item: task, day: day, version: version, after: badClock), home: home)
        }
        #expect(throws: (any Error).self) {
            try make(.init(item: task, day: .distantPast, version: version), home: home)
        }
        #expect(throws: (any Error).self) {
            try make(.init(item: task, day: day, version: version), home: home, others: [task])
        }
        for item in [PlanItem(title: Sample.title, status: .done, completed: day),
                     PlanItem(title: Sample.title, durationDays: 2), PlanItem(title: Sample.title, milestone: true)] {
            #expect(throws: (any Error).self) { try make(.init(item: item, day: day, version: version), home: home) }
        }
        let child = PlanItem(title: Sample.title, localParentID: task.id)
        #expect(throws: (any Error).self) {
            try make(.init(item: task, day: day, version: version), home: home, others: [child])
        }
    }
}

extension SmartSlotTests {
    private enum SplitDay {
        static let morning = 9, evening = 19
        static let next = WeekPolicy.next
        static let half = PlanCapacitySettings.defaultBlock
        static let daily = Sample.hour * 2
        static let total = daily + Sample.hour
        static let after = PlanClock(hour: morning, minute: half)

        static func settings(longEvening: Bool = false) -> PlanCapacitySettings {
            let defaultStart = PlanClock(hour: morning, minute: .zero)
            let defaultEnd = PlanClock(hour: morning + next, minute: .zero)
            let eveningEnd = PlanClock(hour: evening + next + (longEvening ? next : .zero), minute: .zero)
            return PlanCapacitySettings(dailyWorkMinutes: daily, workdayStart: defaultStart, workdayEnd: defaultEnd,
                availabilityWindows: [PlanPolicy.monday: [
                    .init(start: defaultStart, end: defaultEnd),
                    .init(start: .init(hour: evening, minute: .zero), end: eveningEnd)
                ]])
        }
    }

    @Test("长任务跨窗口和日期排完，估时、实际用时和日志不重复")
    func splitAcrossDays() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let tomorrow = try at(.zero, offset: SplitDay.next)
        var study = PlanItem(title: Sample.title, status: .doing, due: tomorrow, estimatedMinutes: SplitDay.total)
        try study.recordWork(.init(kind: .manual, spans: [
            .init(start: day, end: try at(.zero, minute: SplitDay.half))
        ]))
        let request = SmartSlotRequest(item: study, day: day, version: version)
        let plan = try make(request, home: home, settings: SplitDay.settings())
        let split = try #require(plan.split)
        let starts = try [at(SplitDay.morning), at(SplitDay.evening), at(SplitDay.morning, offset: SplitDay.next)]
        #expect(plan.slots.isEmpty && split.canCommit && split.remainingMinutes == .zero)
        #expect(split.slots.map(\.start) == starts)
        let rechecked = try make(request, home: home, settings: SplitDay.settings())
        let result = try plan.splitProposal(refreshed: rechecked, now: day)
        #expect(result.id == study.id && result.planned == day && result.status == study.status)
        #expect(result.estimatedMinutes == study.estimatedMinutes && result.scheduledPartMinutes == SplitDay.total)
        #expect(result.workLog == study.workLog && result.actualMinutes == SplitDay.half)
        let parts = try #require(result.scheduleParts)
        let intervals = try parts.map { try $0.interval() }
        #expect(intervals == split.slots && Set(parts.map(\.id)).count == parts.count)
        #expect(throws: Problem.self) { try make(.init(item: result, day: day, version: version), home: home) }
    }

    @Test("同日整段与更早结束的分段可并列，第二段变化时拒绝提交全部")
    func splitConfirmation() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let study = PlanItem(title: Sample.title, due: day, estimatedMinutes: SplitDay.daily)
        let request = SmartSlotRequest(item: study, day: day, version: version)
        let settings = SplitDay.settings(longEvening: true)
        let plan = try make(request, home: home, settings: settings)
        let single = try #require(plan.slots.first)
        let split = try #require(plan.split)
        let first = try #require(split.slots.first)
        let last = try #require(split.slots.last)
        #expect(split.canCommit && last.end < single.end)
        let event = CalendarBusySpan(start: last.start, end: last.end, isAllDay: false)
        let changed = try make(request, home: home, feed: .init(status: .ready, spans: [event]), settings: settings)
        #expect(throws: Problem.self) { try plan.splitProposal(refreshed: changed, now: day) }
        let next = try make(.init(item: study, day: day, version: version), home: home, settings: settings)
        #expect(throws: Problem.self) { try plan.splitProposal(refreshed: next, now: day) }
        #expect(throws: Problem.self) { try plan.splitProposal(refreshed: plan, now: first.end) }
        #expect(throws: Problem.self) { try plan.proposal(for: first, refreshed: plan, now: day) }
    }

    @Test("Markdown 拖拽改时长后按起点拆分，原文定位保持不变")
    func splitMarkdown() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let note = PlanItem(title: Sample.title, origin: .markdown, due: day,
                            key: .init(library: UUID(), document: UUID()),
                            markdown: .init(line: SplitDay.next, text: Sample.title, heading: nil),
                            estimatedMinutes: Sample.hour)
        let desired = SplitDay.half + Sample.hour
        let request = SmartSlotRequest(item: note, day: day, version: version, minutes: desired, after: SplitDay.after)
        let plan = try make(request, home: home, settings: SplitDay.settings())
        let changed = try plan.splitProposal(refreshed: make(request, home: home, settings: SplitDay.settings()), now: day)
        #expect(changed.key == note.key && changed.markdown == note.markdown)
        #expect(changed.estimatedMinutes == desired && changed.plannedClock == SplitDay.after)
        #expect(changed.scheduleParts?.map(\.minutes) == [SplitDay.half, Sample.hour])
    }

    @Test("会议重复、窗口外日程和其他任务只扣有效分钟，不允许部分提交")
    func splitShortfall() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let study = PlanItem(title: Sample.title, due: day, estimatedMinutes: SplitDay.total)
        let other = PlanItem(title: Sample.privateTitle, planned: day,
                             plannedClock: .init(hour: SplitDay.evening, minute: .zero),
                             estimatedMinutes: SplitDay.half)
        let request = SmartSlotRequest(item: study, day: day, version: version)
        let event = CalendarBusySpan(start: try at(SplitDay.morning),
                                     end: try at(SplitDay.morning, minute: SplitDay.half), isAllDay: false)
        let lunch = CalendarBusySpan(start: try at(SplitDay.morning + SplitDay.next),
                                     end: try at(SplitDay.evening), isAllDay: false)
        let plan = try make(request, home: home, others: [other], feed: .init(status: .ready, spans: [event, event, lunch]),
                            settings: SplitDay.settings())
        let split = try #require(plan.split)
        #expect(!split.canCommit && split.remainingMinutes == SplitDay.total - Sample.hour)
        #expect(throws: Problem.self) { try plan.splitProposal(refreshed: plan, now: day) }
    }
}
