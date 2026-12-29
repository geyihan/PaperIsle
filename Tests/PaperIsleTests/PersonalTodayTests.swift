import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("独立今日任务和空档")
struct PersonalTodayTests {
    private typealias Index = OmniTodayIndex
    private enum Fixture {
        static let date = "2026-12-28"
        static let study = "阅读练习", course = "第七章", project = "课程", tag = "课后作业"
        static let work = "准备交付材料", remote = "检查", urgent = "到期", waiting = "稍后"
        static let today = "今天处理", yesterday = "昨日遗留", tomorrow = "明天开始"
        static let external = "external", absent = "unavailable"
        static let parent = "series", child = "lesson", old = "series.1", historical = "oldLesson"
        static let remoteOnly = "onlyRemoteClock", tagID = "tag"
        static let clock = PlanClock(hour: 9, minute: .zero)
        static let second = PlanClock(hour: 11, minute: .zero)
        static let one = 1, two = 2, three = 3
        static let estimate = 180, half = 30, short = 15
        static let unit = PlanWorkPolicy.secondsPerMinute
        static let halfSeconds = half * unit
        static let shortSpan = TimeInterval(short * unit)
    }
    private typealias F = Fixture
    private let start, prior, tomorrow, nine, eleven: Date

    init() throws {
        let date = try WeekPolicy.decode(F.date)
        start = date
        prior = try #require(PlanPolicy.calendar.date(byAdding: .day, value: -F.one, to: date))
        tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: F.one, to: date))
        nine = try #require(F.clock.exactDate(on: date))
        eleven = try #require(F.second.exactDate(on: date))
    }

    private func personal(_ items: [PlanItem], catalog: OmniCatalog? = nil, enabled: Bool = false,
                          origin: PlanOrigin? = nil, preferences: PlanPreferences = .init()) throws -> Index.Personal {
        try Index.Personal(items: items, catalog: catalog, enabled: enabled, preferences: preferences, origin: origin)
    }

    private func markdown() throws -> PlanItem {
        var item = PlanItem(title: F.course, origin: .markdown, planned: start,
                            project: try PlanFacet.local(F.project), tags: [try PlanFacet.local(F.tag)])
        item.key = .init(library: UUID(), document: UUID())
        item.markdown = .init(line: F.one, text: item.title, heading: nil)
        return item
    }

    @Test("已开始任务的状态保持不变，第一段结束后仍自动定位下一段")
    func advanceSegment() throws {
        let early = PlanSchedulePart(day: start, clock: F.clock, minutes: F.half)
        let later = PlanSchedulePart(day: start, clock: F.second, minutes: F.half)
        var item = PlanItem(title: F.study, status: .doing, estimatedMinutes: F.estimate)
        try item.setScheduleParts([early, later])
        let index = try personal([item])
        let initial = try index.page(now: nine)
        #expect(try initial.nextRefresh == early.interval().end)
        let updated = try index.page(now: initial.nextRefresh)
        let agenda = try TodayAgendaProjection(page: updated, now: initial.nextRefresh,
                                              version: UUID(), catalog: nil, settings: .init())
        #expect(agenda.destinations[item.id]?.partID == later.id)
        #expect(updated.nextRefresh == tomorrow)
    }

    @Test("没有外部目录时一起查看本机和 Markdown，开启可查看外部任务，客户报表保持原范围")
    func sources() throws {
        let local = PlanItem(title: F.work, planned: start)
        let md = try markdown()
        let remote = PlanItem(title: F.remote, origin: .omniFocus, planned: start, remoteID: F.external)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [F.external], parents: [:])
        let tasks = [local, md, remote]
        let offline = try personal(tasks, catalog: catalog)
        let page = try offline.page(now: nine)
        #expect(page.rows(in: .planned).map(\.item) == [local, md])
        #expect(page.rows(in: .planned).allSatisfy { $0.canInspect })
        #expect(try offline.page(now: nine, filter: .init(query: F.tag)).rows(in: .planned).map(\.item) == [md])
        #expect(try personal(tasks, catalog: catalog, enabled: true).page(now: nine).pending == F.three)
        #expect(try personal(tasks, catalog: catalog, enabled: true, origin: .markdown).page(now: nine).pending == F.one)
        #expect(try personal(tasks, catalog: catalog, origin: .omniFocus).page(now: nine).pending == .zero)
        #expect(try Index(catalog: catalog, items: tasks).page(now: nine).rows(in: .planned).map(\.item) == [remote])
        #expect(throws: Problem.self) { try offline.page(now: nine, filter: .init(folderID: F.absent)) }
    }

    @Test("本机创建沿用项目和标签，日期为今天，不需要开启 OmniFocus")
    func localCreation() throws {
        let md = try markdown()
        let project = try #require(md.project)
        let tag = try #require(md.tags.first)
        let filter = Index.Filter(project: .project(project.id), tag: .tag(tag.id))
        let request = filter.localRequest(version: UUID(), at: eleven)
        let draft = try request.resolve(items: [md], preferences: .init(), catalog: nil, enabled: false, now: eleven)
        #expect(!draft.useOmni && draft.omni == nil)
        #expect(draft.local.item.planned == start && draft.local.item.origin == .local)
        #expect(draft.local.item.project == project && draft.local.item.tags == [tag])
    }

    @Test("截止日期按全天处理，提前完成按实际日期，遗留和进行中只出现一次")
    func groups() throws {
        let late = PlanItem(title: F.work, status: .doing, planned: prior, due: prior)
        let due = PlanItem(title: F.urgent, planned: start, due: start)
        let now = PlanItem(title: F.today, planned: start)
        let doing = PlanItem(title: F.study, status: .doing)
        let carry = PlanItem(title: F.yesterday, planned: prior)
        let done = PlanItem(title: F.course, status: .done, planned: tomorrow, completed: nine)
        let next = PlanItem(title: F.tomorrow, planned: tomorrow)
        let past = PlanItem(title: F.waiting, status: .done, planned: start, completed: prior)
        let cancelled = PlanItem(title: F.waiting, status: .cancelled, planned: start)
        let page = try personal([late, due, now, doing, carry, done, next, past, cancelled]).page(now: eleven)
        #expect(page.rows(in: .overdue).map(\.item) == [late])
        #expect(page.rows(in: .dueToday).map(\.item) == [due])
        #expect(page.rows(in: .running).map(\.item) == [doing])
        #expect(page.rows(in: .planned).map(\.item) == [now])
        #expect(page.rows(in: .carryover).map(\.item) == [carry])
        #expect(page.rows(in: .completed).map(\.item) == [done])
        let ids = Index.Group.allCases.flatMap { page.rows(in: $0).map(\.id) }
        #expect(ids.count == Set(ids).count && page.pending + page.completed == ids.count)
    }

    @Test("跨周记录只计当天，同日两段共享一行，另有未来段不误作过期")
    func segmented() throws {
        var item = PlanItem(title: F.study, estimatedMinutes: F.estimate)
        try item.setScheduleParts([.init(day: prior, clock: F.clock, minutes: F.half),
                                   .init(day: start, clock: F.clock, minutes: F.half),
                                   .init(day: start, clock: F.second, minutes: F.half)])
        let directory = try personal([item])
        let early = try directory.page(now: start)
        #expect(early.nextRefresh == nine && early.pending == F.one)
        #expect(early.rows(in: .planned).first?.plannedTime == nine)
        let active = try directory.page(now: nine)
        #expect(active.rows(in: .running).isEmpty)
        #expect(active.rows(in: .planned).map(\.item) == [item])
        #expect(active.rows(in: .planned).first?.phase == .current)
        #expect(active.rows(in: .planned).first?.todaySeconds == .zero)
        #expect(try directory.page(now: active.nextRefresh).nextRefresh == eleven)
        let session = PlanWorkSession(kind: .manual, spans: [
            .init(start: start.addingTimeInterval(-F.shortSpan), end: start.addingTimeInterval(F.shortSpan))])
        try item.recordWork(session)
        try item.recordWork(session)
        let page = try personal([item]).page(now: eleven)
        #expect(page.pending == F.one && item.actualSeconds == F.halfSeconds)
        #expect(page.rows(in: .running).first?.phase == .doing)
        #expect(page.rows(in: .running).first?.todaySeconds == F.short * F.unit)
        try item.setScheduleParts([.init(day: prior, clock: F.clock, minutes: F.half),
                                   .init(day: tomorrow, clock: F.second, minutes: F.half)])
        let between = try personal([item]).page(now: eleven)
        #expect(between.rows(in: .running).first?.todaySeconds == F.short * F.unit)
        try item.removeWork(session.id)
        #expect(try personal([item]).page(now: eleven).pending == .zero)
    }

    @Test("与日看板采用同一时刻，多日排期覆盖末日，不预支时钟回退后的时间或成果")
    func cutoff() throws {
        let across = PlanItem(title: F.course, planned: prior, durationDays: F.two)
        let completed = PlanItem(title: F.today, status: .done, planned: start, completed: eleven)
        var logging = PlanItem(title: F.work, planned: start)
        try logging.recordWork(.init(kind: .manual, spans: [
            .init(start: nine.addingTimeInterval(-F.shortSpan), end: nine.addingTimeInterval(F.shortSpan))]))
        let index = try personal([across, completed, logging])
        let page = try index.page(now: nine)
        #expect(page.rows(in: .planned).map(\.item) == [across])
        #expect(page.rows(in: .carryover).isEmpty && page.completed == .zero)
        #expect(page.rows(in: .running).first?.todaySeconds == F.short * F.unit)
        #expect(page.nextRefresh == eleven)
        let later = try index.page(now: eleven)
        #expect(later.completed == F.one)
        #expect(later.rows(in: .running).first?.todaySeconds == F.halfSeconds)
    }

    @Test("失效筛选保留为空，工作范围和重复标识检查不能由个人视图绕过")
    func stale() throws {
        let item = try markdown()
        var preferences = PlanPreferences()
        preferences.workScope.excludedProjects = [try #require(item.project?.id)]
        let page = try personal([item], preferences: preferences).page(now: eleven)
        #expect(page.projects.isEmpty && page.tags.isEmpty && page.pending == .zero)
        let missing = try personal([item]).page(now: eleven, filter: .init(project: .project(F.absent)))
        #expect(missing.unavailable && missing.pending == .zero)
        #expect(throws: Problem.self) { try personal([item, item]) }
        #expect(throws: Problem.self) { try personal([item]).page(now: .init(timeIntervalSinceReferenceDate: .nan)) }
    }

    @Test("完整占用挡住工作和学习时段，分段镜像及显示用事件不重复扣减")
    func availability() throws {
        var task = PlanItem(title: F.course, estimatedMinutes: F.estimate)
        try task.setScheduleParts([.init(day: start, clock: F.clock, minutes: F.half),
                                   .init(day: start, clock: F.second, minutes: F.half)])
        let event = CalendarBusySpan(start: nine.addingTimeInterval(TimeInterval(F.halfSeconds)),
                                     end: eleven, isAllDay: false)
        let display = CalendarBusySpan(start: nine, end: tomorrow, isAllDay: false, displayOnly: true)
        let preferences = PlanPreferences(capacitySettings: .init(dailyWorkMinutes: F.estimate))
        let result = try TodayAvailability(items: [task], catalog: nil, enabled: false, preferences: preferences,
            dependencies: [], version: UUID(), now: nine, feed: .init(status: .ready, spans: [event, event, display]),
            includeCalendar: true, readable: true)
        let slots = try result.windows(at: nine)
        #expect(slots.count == F.one)
        #expect(slots.first?.start == eleven.addingTimeInterval(TimeInterval(F.halfSeconds)))
        #expect(slots.first?.duration == TimeInterval(F.halfSeconds))
        #expect(throws: Problem.self) {
            try TodayAvailability(items: [task], catalog: nil, enabled: false, preferences: preferences,
                dependencies: [], version: UUID(), now: nine, feed: .init(status: .denied),
                includeCalendar: true, readable: false)
        }
    }

    private func offline(_ items: [PlanItem], catalog: OmniCatalog) throws -> [DateInterval] {
        let settings = PlanCapacitySettings(dailyWorkMinutes: F.estimate, defaultBlockMinutes: F.half)
        let result = try TodayAvailability(items: items, catalog: catalog, enabled: false,
            preferences: .init(capacitySettings: settings), dependencies: [], version: UUID(), now: nine,
            feed: .init(status: .off), includeCalendar: false, readable: false)
        return try result.windows(at: nine)
    }

    private func localClock(_ id: String) -> PlanItem {
        var item = ActionFixture.item(id)
        item.planned = start
        item.plannedClock = F.clock
        return item
    }

    @Test("今日完成保留历史实例及其子任务和已完成项目，仅允许编辑当前实例")
    func readOnlyHistory() throws {
        let tasks = [F.parent, F.old, F.historical].map { key in
            PlanItem(title: key, origin: .omniFocus, status: .done, completed: nine,
                     project: ActionFixture.facet, remoteID: key)
        }
        var catalog = ActionFixture.catalog(tasks, parents: [F.old: F.parent, F.historical: F.old])
        catalog.completionStates?[F.old] = .init(repeating: false, past: true, modified: nil)
        let page = try personal(tasks, catalog: catalog, enabled: true).page(now: eleven)
        let rows = page.rows(in: .completed)
        #expect(rows.count == F.three)
        #expect(rows.filter(\.canInspect).compactMap { $0.item.remoteID } == [F.parent])
        #expect(rows.filter(\.canOpenOmniFocus).compactMap { $0.item.remoteID } == [F.parent])
        var project = try #require(catalog.projects.first)
        project.status = .done
        let closed = OmniCatalog(folders: [], projects: [project], taskIDs: catalog.taskIDs,
            parents: catalog.parents, tags: catalog.tags, plannedDates: catalog.plannedDates,
            displayOnly: catalog.displayOnly, completionStates: catalog.completionStates, taskMeta: catalog.taskMeta)
        let completed = try personal(tasks, catalog: closed, enabled: true).page(now: eleven)
        #expect(completed.completed == F.three)
        #expect(completed.rows(in: .completed).allSatisfy { !$0.canInspect })
        let legacy = try Index(catalog: closed, items: tasks).page(now: eleven)
        #expect(legacy.completed == F.three)
        #expect(legacy.rows(in: .completed).allSatisfy { !$0.canInspect && !$0.canOpenOmniFocus })
    }

    @Test("混合来源标签可以超过单一外部目录上限，外部目录上限保持不变")
    func localFacetLimit() throws {
        let labels = (.zero...PlanPolicy.maxRemote).map {
            PlanFacet(id: F.tagID + String($0), path: [F.tag + String($0)])
        }
        let items = stride(from: Int.zero, to: labels.count, by: PlanPolicy.maxTags).map { index in
            PlanItem(title: F.work, planned: start, tags: Array(labels[index...].prefix(PlanPolicy.maxTags)))
        }
        let page = try personal(items).page(now: nine)
        #expect(page.tags.count == labels.count && page.pending == items.count)
        #expect(try OmniFacetList(page.tags, source: .todayTags).entries.count == labels.count)
        #expect(throws: Problem.self) { try OmniFacetList(page.tags) }
    }

    @Test("客户清单的仅日期截止与个人清单一致，外部精确午夜仍按实际时刻")
    func customerDueDate() throws {
        let local = PlanItem(title: F.work, due: start)
        let external = PlanItem(title: F.remote, origin: .omniFocus, due: start, remoteID: F.external)
        let day = PlanFilter(scope: .day, focus: nine).interval
        #expect(Index.group(for: local, schedule: nil, at: nine, day: day) == .dueToday)
        #expect(Index.group(for: external, schedule: nil, at: nine, day: day) == .overdue)
    }

    @Test("停用外部扩展后，父子同段仅扣一次，不借用目录估时与外部时刻")
    func offlineReservation() throws {
        var external = ActionFixture.item(F.remoteOnly)
        external.planned = start
        external.remotePlan = start
        let tasks = [localClock(F.parent), localClock(F.child), external]
        var catalog = ActionFixture.catalog(tasks, parents: [F.child: F.parent])
        catalog.plannedDates?[F.remoteOnly] = eleven
        catalog.taskMeta?[F.child] = .init(estimatedMinutes: F.estimate)
        let slots = try offline(tasks, catalog: catalog)
        #expect(slots == [DateInterval(start: nine.addingTimeInterval(TimeInterval(F.halfSeconds)),
                                       end: nine.addingTimeInterval(TimeInterval(F.estimate * F.unit)))])
    }

    @Test("历史子任务不能挤占今日空档，已完成与已放弃项目不参与离线排期")
    func offlineHistory() throws {
        var historical = localClock(F.historical)
        historical.plannedClock = F.second
        let tasks = [localClock(F.parent), localClock(F.old), historical]
        var catalog = ActionFixture.catalog(tasks, parents: [F.old: F.parent, F.historical: F.old])
        catalog.completionStates?[F.old] = .init(repeating: false, past: true, modified: nil)
        let end = nine.addingTimeInterval(TimeInterval(F.estimate * F.unit))
        let live = try offline(tasks, catalog: catalog)
        #expect(live == [DateInterval(start: nine.addingTimeInterval(TimeInterval(F.halfSeconds)), end: end)])
        var project = try #require(catalog.projects.first)
        for state in [OmniCatalog.ProjectStatus.done, .dropped] {
            project.status = state
            let closed = OmniCatalog(folders: [], projects: [project], taskIDs: catalog.taskIDs,
                parents: catalog.parents, tags: catalog.tags, plannedDates: catalog.plannedDates,
                displayOnly: catalog.displayOnly, completionStates: catalog.completionStates, taskMeta: catalog.taskMeta)
            #expect(try offline(tasks, catalog: closed) == [DateInterval(start: nine, end: end)])
        }
    }
}
