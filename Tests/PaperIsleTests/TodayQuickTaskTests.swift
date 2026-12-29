import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("今日时间轴快建与清单定位")
struct TodayQuickTaskTests {
    private enum F {
        static let monday = "2026-12-28", title = "复习课程笔记", existing = "整理邮件"
        static let project = "个人学习", tag = "课后练习", absent = "absent"
        static let dirtyTitle = "  " + title + "  "
        static let invalidTitles = ["", "   ", "第一行\n第二行", String(repeating: "字", count: PlanPolicy.maxTitle + one)]
        static let invalidAmounts = ["", "0", "-1", "1.5", "30分", "１２", " 15", "9999999999999999999999999"]
        static let earlier = PlanClock(hour: 9, minute: .zero)
        static let current = PlanClock(hour: 10, minute: .zero)
        static let target = PlanClock(hour: 11, minute: .zero)
        static let later = PlanClock(hour: 14, minute: .zero)
        static let one = 1, pair = 2
        static let normal = PlanCapacitySettings.defaultBlock
        static let short = DayTimelineLayout.minBlockMinutes - one
        static let hour = PlanClock.minutesPerHour
        static let evening = PlanClock(hour: 22, minute: .zero)
        static let longEstimate = 960
        static let second = TimeInterval(one)
        static let minute = GanttSlotPlan.secondsPerMinute
    }
    private let day, now: Date
    private let opening: DateInterval

    init() throws {
        let day = try WeekPolicy.decode(F.monday)
        self.day = day
        now = try #require(F.current.exactDate(on: day))
        opening = DateInterval(start: try #require(F.target.exactDate(on: day)), duration: TimeInterval(F.hour) * F.minute)
    }

    private func draft(_ minutes: Int = F.normal, filter: OmniTodayIndex.Filter = .init(),
                       version: UUID = UUID()) throws -> TodayQuickTask {
        let scope = TodaySlotPlan.Scope(version: version, enabled: false, pending: false, filter: filter, origin: nil)
        return try TodayQuickTask(title: F.dirtyTitle, amount: String(minutes), opening: opening, scope: scope, now: now)
    }

    private func snapshot(_ items: [PlanItem] = [], preferences: PlanPreferences = .init(),
                          feed: CalendarBusyFeed.Result = .init(status: .off)) -> TodaySlotPlan.Snapshot {
        .init(items: items, catalog: nil, preferences: preferences, dependencies: [], feed: feed,
              includeCalendar: feed.status != .off, readable: feed.status == .ready)
    }

    @MainActor
    @Test("快建沿用项目和标签，确认前不写入，拒绝后未残留占位，保存后可重新读取")
    func persistence() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let project = try PlanFacet.local(F.project), tag = try PlanFacet.local(F.tag)
        let source = PlanItem(title: F.existing, project: project, tags: [tag])
        try store.save(source, replacing: nil)
        let filter = OmniTodayIndex.Filter(project: .project(project.id), tag: .tag(tag.id))
        let request = try draft(filter: filter, version: store.generation)
        let task = try request.prepare(snapshot(store.items, preferences: store.preferences), now: now)
        #expect(task.title == F.title && task.origin == .local && task.status == .todo)
        #expect(task.tags == [tag] && task.project == project)
        #expect(task.planned == day && task.plannedClock == F.target && task.estimatedMinutes == F.normal)
        #expect(task.scheduleParts == nil && task.actualSeconds == .zero && task.progressLog == nil)
        #expect(store.items == [source])
        #expect(throws: Problem.self) {
            try store.save(task, replacing: nil) { throw PlanArchivePolicy.stale }
        }
        #expect(PlanStore(home: home).items == [source])
        try store.checkRevision(request.scope.version)
        try store.save(task, replacing: nil)
        let reloaded = PlanStore(home: home)
        #expect(reloaded.issue == nil && reloaded.items.count == F.pair)
        var saved = task
        saved.original = day
        #expect(reloaded.items == [saved, source])
        #expect(throws: Problem.self) { try store.checkRevision(request.scope.version) }
    }

    @Test("短于最小时块的任务只保留一段，结束处可立即排其他任务")
    func shortReservation() throws {
        let request = try draft(F.short)
        let task = try request.prepare(snapshot(), now: now)
        let parts = try #require(task.scheduleParts)
        #expect(parts.count == F.one && task.scheduledPartMinutes == F.short)
        #expect(try parts.first?.interval() == request.interval)
        let adjacent = DateInterval(start: request.interval.end, end: opening.end)
        let other = try TodayQuickTask(title: F.existing, amount: String(F.normal), opening: adjacent,
                                       scope: request.scope, now: now)
        let next = try other.prepare(snapshot([task]), now: now)
        #expect(next.plannedClock?.exactDate(on: day) == request.interval.end)
    }

    @Test("空白、多行和超限名称，非法分钟，过期、非整分钟与越界时段不能创建")
    func invalidFields() throws {
        let scope = try draft().scope
        for title in F.invalidTitles {
            #expect(throws: Problem.self) {
                try TodayQuickTask(title: title, amount: String(F.normal), opening: opening, scope: scope, now: now)
            }
        }
        for amount in F.invalidAmounts + [String(F.hour + F.one)] {
            #expect(throws: Problem.self) {
                try TodayQuickTask(title: F.title, amount: amount, opening: opening, scope: scope, now: now)
            }
        }
        let tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: F.one, to: day))
        for span in [DateInterval(start: day, end: now),
                     DateInterval(start: opening.start.addingTimeInterval(F.second), end: opening.end),
                     DateInterval(start: opening.start, end: tomorrow.addingTimeInterval(F.minute))] {
            #expect(throws: Problem.self) {
                try TodayQuickTask(title: F.title, amount: String(F.normal), opening: span, scope: scope, now: now)
            }
        }
        #expect(throws: Problem.self) { try draft(filter: .init(folderID: F.absent)) }
    }

    @Test("项目或标签失效、工作范围已排除、长短里程碑任务均不写入")
    func scopeAndMilestone() throws {
        let project = try PlanFacet.local(F.project), tag = try PlanFacet.local(F.tag)
        let source = PlanItem(title: F.existing, project: project, tags: [tag])
        let filter = OmniTodayIndex.Filter(project: .project(project.id), tag: .tag(tag.id))
        let request = try draft(filter: filter)
        var excluded = PlanPreferences()
        excluded.workScope.excludedProjects = [project.id]
        #expect(throws: Problem.self) { try request.prepare(snapshot([source], preferences: excluded), now: now) }
        #expect(throws: Problem.self) { try request.prepare(snapshot(), now: now) }
        let noTag = PlanItem(title: F.existing, project: project)
        #expect(throws: Problem.self) { try request.prepare(snapshot([noTag]), now: now) }
        let milestone = PlanPreferences(capacitySettings: .init(milestoneTagID: tag.id))
        for length in [F.short, F.normal] {
            let proposal = try draft(length, filter: filter)
            #expect(throws: Problem.self) {
                try proposal.prepare(snapshot([source], preferences: milestone), now: now)
            }
        }
    }

    @Test("搜索外占用、过期或新增的日历冲突、满载均阻止快建和已有任务排入同一空档")
    func occupancy() throws {
        let request = try draft(filter: .init(query: F.title))
        let candidate = PlanItem(title: F.title, estimatedMinutes: F.normal)
        let occupied = PlanItem(title: F.existing, planned: day, plannedClock: F.target, estimatedMinutes: F.normal)
        let busy = CalendarBusySpan(start: opening.start, end: opening.end, isAllDay: false)
        let base = snapshot([candidate], feed: .init(status: .ready))
        let scheduled = try request.prepare(base, now: now)
        let listing = try TodaySlotPlan(opening: opening, scope: request.scope, snapshot: base, now: now)
        #expect(listing.candidates.map(\.item) == [candidate])
        #expect(listing.candidates.first?.minutes == scheduled.estimatedMinutes)
        #expect(throws: Problem.self) { try request.prepare(base, now: opening.start.addingTimeInterval(F.second)) }
        for changed in [snapshot([candidate, occupied]), snapshot([candidate], feed: .init(status: .partial)),
                        snapshot([candidate], feed: .init(status: .ready, spans: [busy]))] {
            #expect(throws: Problem.self) { try request.prepare(changed, now: now) }
            #expect(throws: Problem.self) {
                try TodaySlotPlan(opening: opening, scope: request.scope, snapshot: changed, now: now)
            }
        }
        let floating = PlanItem(title: F.existing, planned: day, estimatedMinutes: F.hour)
        for settings in [PlanCapacitySettings(mode: .count, dailyCountLimit: F.one),
                         PlanCapacitySettings(dailyWorkMinutes: F.hour)] {
            let full = snapshot([candidate, floating], preferences: .init(capacitySettings: settings))
            #expect(throws: Problem.self) { try request.prepare(full, now: now) }
            #expect(try TodaySlotPlan(opening: opening, scope: request.scope, snapshot: full, now: now).candidates.isEmpty)
        }
    }

    @Test("新会议从所选任务结束时刻开始不算冲突，提前一秒即拒绝")
    func exactBoundary() throws {
        let proposal = try draft()
        let adjacent = CalendarBusySpan(start: proposal.interval.end, end: opening.end, isAllDay: false)
        let overlap = CalendarBusySpan(start: proposal.interval.end.addingTimeInterval(-F.second),
                                       end: opening.end, isAllDay: false)
        let safe = snapshot(feed: .init(status: .ready, spans: [adjacent]))
        let task = try proposal.prepare(safe, now: now)
        #expect(task.estimatedMinutes == F.normal && task.plannedClock == F.target)
        let changed = snapshot(feed: .init(status: .ready, spans: [overlap]))
        #expect(throws: Problem.self) { try proposal.prepare(changed, now: now) }
    }

    @Test("分段用任务和分段双标识定位，取消、隐藏和次日时段不显示，完成、固定和父任务不能拖入空档")
    func projection() throws {
        let project = try PlanFacet.local(F.project)
        let tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: F.one, to: day))
        var split = PlanItem(title: F.title, project: project, estimatedMinutes: F.hour * F.pair)
        let early = PlanSchedulePart(day: day, clock: F.earlier, minutes: F.normal)
        let late = PlanSchedulePart(day: day, clock: F.later, minutes: F.normal)
        try split.setScheduleParts([early, late, .init(day: tomorrow, clock: F.target, minutes: F.normal)])
        let done = PlanItem(title: F.existing, status: .done, planned: day, completed: now, project: project,
                            plannedClock: F.earlier, estimatedMinutes: F.normal)
        let pinned = PlanItem(title: F.existing, planned: day, project: project, schedulePinned: true)
        let parent = PlanItem(title: F.existing, planned: day, project: project)
        let child = PlanItem(title: F.title, planned: day, project: project, localParentID: parent.id)
        let hidden = PlanItem(title: F.existing, planned: day, plannedClock: F.target)
        let cancelled = PlanItem(title: F.title, status: .cancelled, planned: day, project: project, plannedClock: F.target)
        let items = [split, done, pinned, parent, child, hidden, cancelled]
        let personal = try OmniTodayIndex.Personal(items: items, catalog: nil, enabled: false, preferences: .init(), origin: nil)
        let page = try personal.page(now: now, filter: .init(project: .project(project.id)))
        let version = UUID()
        let agenda = try TodayAgendaProjection(page: page, now: now, version: version, catalog: nil, settings: .init())
        #expect(agenda.version == version && agenda.timed == [split.id, done.id])
        #expect(agenda.draggable == [split.id, child.id])
        #expect(agenda.blocks(in: .pending).map(\.taskID) == [split.id, split.id])
        #expect(agenda.blocks(in: .pending).compactMap(\.partID) == [early.id, late.id])
        let intervals = try [early.interval(), late.interval()]
        #expect(agenda.blocks(in: .pending).map(\.interval) == intervals)
        let target = try #require(agenda.destinations[split.id])
        #expect(target.partID == late.id && target.interval.start == intervals.last?.start)
        let forward = TodayAgenda.Focus(block: target)
        #expect(forward.destination == .task(split.id, late.id))
        #expect(forward != TodayAgenda.Focus(block: target))
        let reverse = TodayAgenda.Focus(row: split.id)
        #expect(reverse.destination == nil && reverse.taskID == forward.taskID)
        #expect(agenda.blocks(in: .completed).map(\.taskID) == [done.id])
        #expect(Set(agenda.blocks(in: .all).map(\.taskID)) == agenda.timed)
        for block in agenda.blocks(in: .all) {
            #expect(page.group(containing: block.taskID) != nil)
        }
    }

    @Test("按项数快建受当天时长约束，空档较长时预览上限和实际保存一致")
    func countLimit() throws {
        let settings = PlanCapacitySettings(mode: .count, dailyCountLimit: F.one, dailyWorkMinutes: F.hour)
        let prefs = PlanPreferences(capacitySettings: settings)
        let available = try TodayAvailability(items: [], catalog: nil, enabled: false, preferences: prefs,
            dependencies: [], version: UUID(), now: now, feed: .init(status: .off), includeCalendar: false, readable: false)
        #expect(available.newTaskMinutes == F.hour)
        let longer = DateInterval(start: opening.start, duration: F.minute * TimeInterval(F.hour * F.pair))
        let excessive = try TodayQuickTask(title: F.title, amount: String(F.hour + F.normal), opening: longer,
                                          scope: draft().scope, now: now)
        let state = snapshot(preferences: prefs)
        #expect(throws: Problem.self) { try excessive.prepare(state, now: now) }
        #expect(try draft(F.hour).prepare(state, now: now).estimatedMinutes == F.hour)
    }

    @Test("跨日多天任务仅首日固定，里程碑在时间轴仅标示时刻")
    func timeMarkers() throws {
        let previous = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -F.one, to: day))
        let carry = PlanItem(title: F.existing, planned: previous, due: now, plannedClock: F.evening,
                             estimatedMinutes: F.longEstimate, durationDays: F.pair)
        let marker = PlanItem(title: F.title, planned: day, plannedClock: F.target, milestone: true)
        let index = try OmniTodayIndex.Personal(items: [carry, marker], catalog: nil, enabled: false,
                                                preferences: .init(), origin: nil)
        let page = try index.page(now: now, filter: .init())
        #expect(page.group(containing: carry.id) != nil)
        let agenda = try TodayAgendaProjection(page: page, now: now, version: UUID(), catalog: nil, settings: .init())
        #expect(agenda.timed == [marker.id])
        #expect(!agenda.draggable.contains(marker.id))
        #expect(agenda.destinations[marker.id]?.interval.duration == .zero)
    }

    @Test("显式拖入才能改动单一时段，保留实际记录与估时，固定、当前和放不下的时段不改期")
    func deliberateRetiming() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let scope = try draft().scope
        let item = PlanItem(title: F.title, planned: day, plannedClock: F.later, estimatedMinutes: F.hour)
        let full = PlanPreferences(capacitySettings: .init(dailyWorkMinutes: F.hour))
        let source = snapshot([item], preferences: full)
        let regular = try TodaySlotPlan(opening: opening, scope: scope, snapshot: source, now: now)
        #expect(regular.candidates.isEmpty)
        let explicit = try TodaySlotPlan(opening: opening, scope: scope, snapshot: source, now: now, moving: item.id)
        let candidate = try #require(explicit.candidates.first)
        #expect(candidate.item == item && !candidate.canShorten && candidate.minutes == F.hour)
        let archive = GanttLagArchive(home: home)
        let preview = try explicit.preview(candidate, minutes: F.hour, snapshot: source, now: now, archive: archive)
        let refreshed = try explicit.preview(candidate, minutes: F.hour, snapshot: source, now: now,
                                             archive: archive, previous: preview)
        var expected = item
        expected.plannedClock = F.target
        #expect(try preview.updates(refreshed: refreshed, now: now) == [expected])
        var pinned = item, current = item, long = item
        pinned.schedulePinned = true
        current.plannedClock = F.current
        long.estimatedMinutes = F.hour + F.one
        for blocked in [pinned, current, long] {
            let options = try TodaySlotPlan(opening: opening, scope: scope, snapshot: snapshot([blocked]),
                                            now: now, moving: blocked.id)
            #expect(options.candidates.isEmpty)
        }
    }

    @MainActor
    @Test("确认改期时原时段恰好开始，拒绝旧预览并保留原排期，结束后可重新预览")
    func retimingAtOriginalStart() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.save(PlanItem(title: F.title, planned: day, plannedClock: F.target,
                                estimatedMinutes: F.hour), replacing: nil)
        let item = try #require(store.items.first)
        let source = snapshot(store.items, preferences: store.preferences)
        let scope = try draft(version: store.generation).scope
        let destination = DateInterval(start: try #require(F.later.exactDate(on: day)), duration: opening.duration)
        let archive = GanttLagArchive(home: home)
        func propose(at time: Date, previous: SmartBatchPlan? = nil) throws -> SmartBatchPlan {
            let list = try TodaySlotPlan(opening: destination, scope: scope, snapshot: source,
                                         now: time, moving: item.id)
            let choice = try #require(list.candidates.first)
            return try list.preview(choice, minutes: F.hour, snapshot: source, now: time,
                                    archive: archive, previous: previous)
        }
        let preview = try propose(at: now)
        let before = opening.start.addingTimeInterval(-F.second)
        let refreshed = try propose(at: before, previous: preview)
        #expect(try preview.updates(refreshed: refreshed, now: before).count == F.one)
        #expect(throws: Problem.self) {
            _ = try store.commitSmartBatch(preview, refreshed: refreshed, calendarRevision: UUID(), now: opening.start)
        }
        #expect(store.generation == scope.version && store.smartBatchUndo == nil)
        #expect(PlanStore(home: home).items == [item])
        let after = try propose(at: opening.end, previous: preview)
        #expect(throws: Problem.self) { try preview.updates(refreshed: after, now: opening.end) }
        #expect(try after.updates(refreshed: after, now: opening.end).count == F.one)
    }
}
