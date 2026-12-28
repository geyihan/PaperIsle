import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("Apple 日历项目映射与执行实例")
struct CalendarTaskProjectionTests {
    private typealias Projection = CalendarTaskProjection
    private enum F {
        static let day = "2026-12-28", title = "计划任务", projectName = "样例项目"
        static let key = "shared", parent = "parent", action = "action", prior = "action.0"
        static let outer = "上层", inner = "下层", inbox = "inbox"
        static let clock = PlanClock(hour: 9, minute: 0)
        static let local = "local-calendar", notes = "notes-calendar", work = "work-calendar"
        static let root = "root-calendar", child = "child-calendar", fallback = "default-calendar"
        static let project = PlanFacet(id: key, path: [outer, inner, projectName])
        static let estimate = 45
        static let short = 8
        static let afternoon = PlanClock(hour: 14, minute: 30)
        static let line = 1
    }

    private let day: Date
    init() throws { day = try WeekPolicy.decode(F.day) }

    private var config: CalendarSyncConfig {
        var value = CalendarSyncConfig()
        value.enabled = true
        value.origins = Set(PlanOrigin.allCases)
        value.defaultCalendarID = F.fallback
        return value
    }

    private var remote: PlanItem {
        PlanItem(title: F.title, origin: .omniFocus, planned: day, original: day,
                 project: F.project, remoteID: F.action, remotePlan: day)
    }

    private func directory() throws -> OmniCatalog {
        let start = try #require(F.clock.exactDate(on: day))
        return OmniCatalog(
            folders: [.init(id: F.parent, name: F.outer, parentID: nil),
                      .init(id: F.key, name: F.inner, parentID: F.parent)],
            projects: [.init(id: F.key, name: F.projectName, folderID: F.key)],
            taskIDs: [F.action], parents: [:], tags: [],
            plannedDates: [F.action: start.addingTimeInterval(17)], displayOnly: [],
            completionStates: [F.action: .init(repeating: false, past: false, modified: nil)],
            taskMeta: [F.action: .init(estimatedMinutes: F.estimate)])
    }

    private func page(_ items: [PlanItem], catalog: OmniCatalog? = nil, enabled: Bool = true,
                      preferences: PlanPreferences = .init(), rules: CalendarSyncConfig? = nil,
                      calendar: Calendar = PlanPolicy.calendar) throws -> Projection {
        try Projection(items: items, preferences: preferences, catalog: catalog,
                       omniEnabled: enabled, config: rules ?? config, calendar: calendar)
    }

    @Test("同一项目的不同任务来源各自映射，关闭来源仍可编辑其映射")
    func originIsolation() throws {
        let local = PlanItem(title: F.title, planned: day, project: F.project, plannedClock: F.clock)
        let note = PlanItem(title: F.title, origin: .markdown, planned: day,
                            key: EntryKey(library: UUID(), document: UUID()), project: F.project,
                            markdown: .init(line: 1, text: F.title, heading: nil), plannedClock: F.clock)
        let inbox = PlanItem(title: F.inbox, planned: day, plannedClock: F.clock)
        let items = [local, note, remote, inbox]
        let data = try directory()
        var rules = CalendarSyncConfig()
        rules.origins = []
        let draft = try page(items, catalog: data, rules: rules)
        #expect(draft.tasks.isEmpty)
        let projects = draft.projects.filter { !$0.isFolder }
        #expect(Set(projects.map(\.id)).count == PlanOrigin.allCases.count)
        #expect(projects.allSatisfy { LibraryFormat.validDigest($0.id) })
        rules = config
        let targets: [PlanOrigin: String] = [.local: F.local, .markdown: F.notes, .omniFocus: F.work]
        for project in projects { rules.mappings[project.id] = targets[project.origin] }
        let active = try page(items, catalog: data, rules: rules)
        for item in items where item.project != nil {
            #expect(active.tasks[item.reviewIdentity]?.calendarID == targets[item.origin])
        }
        #expect(active.tasks[inbox.id]?.calendarID == F.fallback)
        rules.defaultCalendarID = nil
        rules.mappings = rules.mappings.filter { $0.value == F.work }
        let explicit = try page(items, catalog: data, rules: rules)
        #expect(explicit.tasks[inbox.id]?.calendarID == nil)
        #expect(explicit.tasks[local.id]?.calendarID == nil)
        #expect(explicit.tasks[note.id]?.calendarID == nil)
        rules.origins.remove(.markdown)
        let restricted = try page(items, catalog: data, rules: rules)
        #expect(restricted.tasks[note.id] == nil)
        #expect(restricted.projects == draft.projects)
        let offline = try page(items, catalog: data, enabled: false, rules: rules)
        #expect(!offline.projects.contains { $0.origin == .omniFocus })
        #expect(Set(offline.tasks.keys) == [local.id, inbox.id])
    }

    @Test("项目优先于最近的文件夹，目录改名或同名都不重新绑定")
    func folderPriority() throws {
        let row = remote
        let data = try directory()
        let choices = try page([row], catalog: data).projects
        let root = try #require(choices.first { $0.name == F.outer })
        let child = try #require(choices.first { $0.name == F.inner })
        let project = try #require(choices.first { !$0.isFolder })
        #expect(child.isFolder && child.id != project.id)
        var rules = config
        for (choice, target) in [(root, F.root), (child, F.child), (project, F.work)] {
            rules.mappings[choice.id] = target
            let result = try page([row], catalog: data, rules: rules)
            #expect(result.tasks[row.id]?.calendarID == target)
        }
        let renamed = OmniCatalog(folders: data.folders,
            projects: [.init(id: F.key, name: F.title, folderID: F.key),
                       .init(id: F.parent, name: F.title, folderID: F.key)],
            taskIDs: [], parents: [:])
        let options = try page([], catalog: renamed, rules: rules).projects.filter { !$0.isFolder }
        #expect(options.contains { $0.id == project.id && $0.name == F.title })
        #expect(Set(options.map(\.fullName)).count == renamed.projects.count)
        #expect(Set(options.map(\.id)).count == renamed.projects.count)
    }

    @Test("工作范围不可用时拒绝同步，排除的项目无候选也不走默认日历")
    func restricted() throws {
        var preferences = PlanPreferences()
        preferences.workScope.excludedProjects = [F.key]
        let result = try page([remote], catalog: directory(), preferences: preferences)
        #expect(result.tasks.isEmpty)
        #expect(result.projects.allSatisfy { $0.isFolder })
        preferences.workScope.includedFolders = [F.parent]
        #expect(throws: Problem.self) { try page([remote], enabled: false, preferences: preferences) }
        #expect(throws: Problem.self) { try page([remote], catalog: ActionFixture.catalog([])) }
    }

    @Test("本地排期覆盖外部时刻，外部估时回退、默认时长与最小时段遵循时间网格")
    func timing() throws {
        let data = try directory()
        var row = remote
        let original = try page([row], catalog: data)
        let inherited = try #require(original.tasks[row.id]?.interval)
        #expect(inherited.start == F.clock.exactDate(on: day))
        #expect(inherited.duration == TimeInterval(F.estimate) * GanttSlotPlan.secondsPerMinute)
        row.planned = PlanPolicy.calendar.date(byAdding: .day, value: 1, to: day)
        let changed = try page([row], catalog: data)
        let moved = try #require(changed.tasks[row.id])
        #expect(moved.interval == nil && !moved.invalidTime)
        let newClock = PlanClock(hour: 13, minute: 30)
        row.plannedClock = newClock
        row.estimatedMinutes = PlanCapacitySettings.estimatedRange.lowerBound
        let assigned = try page([row], catalog: data)
        let edited = try #require(assigned.tasks[row.id]?.interval)
        let next = try #require(row.planned)
        #expect(edited.start == newClock.exactDate(on: next))
        #expect(edited.duration == TimeInterval(DayTimelineLayout.minBlockMinutes) * GanttSlotPlan.secondsPerMinute)
        let local = PlanItem(title: F.title, planned: day, plannedClock: F.clock)
        var settings = PlanCapacitySettings()
        settings.defaultBlockMinutes = try #require(PlanCapacitySettings.blockChoices.last)
        let result = try page([local], preferences: PlanPreferences(capacitySettings: settings))
        #expect(result.tasks[local.id]?.interval?.duration == TimeInterval(settings.defaultBlockMinutes) * GanttSlotPlan.secondsPerMinute)
    }

    @Test("本地和 Markdown 的分段排期均只投影首段，短段不放大，任务总估时不参与镜像")
    func firstPart() throws {
        var local = PlanItem(title: F.title, project: F.project, estimatedMinutes: F.estimate)
        var note = PlanItem(title: F.title, origin: .markdown, key: EntryKey(library: UUID(), document: UUID()),
                            project: F.project, markdown: .init(line: F.line, text: F.title, heading: nil))
        let first = PlanSchedulePart(day: day, clock: F.clock, minutes: F.short)
        let next = PlanSchedulePart(day: day, clock: F.afternoon, minutes: F.estimate - F.short)
        try local.setScheduleParts([next, first])
        try note.setScheduleParts([.init(day: day, clock: F.clock, minutes: F.short),
                                   .init(day: day, clock: F.afternoon, minutes: F.estimate)])
        let items = [local, note]
        let result = try page(items)
        let firstInterval = try first.interval()
        #expect(result.tasks.count == items.count)
        for item in items {
            let row = try #require(result.tasks[item.reviewIdentity])
            #expect(!row.invalidTime && row.interval == firstInterval && row.item == item)
        }
        #expect(CalendarMirrorIndex.scheduled(items, catalog: nil) == Set(items.map(\.reviewIdentity)))
    }

    @Test("只同步叶任务，子项已完成或未定时也不能把父任务当作独立任务同步")
    func independentChildren() throws {
        let local = PlanItem(title: F.parent, planned: day, plannedClock: F.clock)
        var child = PlanItem(title: F.title, planned: day, localParentID: local.id, plannedClock: F.clock)
        let parent = PlanItem(title: F.parent, origin: .omniFocus, planned: day,
                              remoteID: F.parent, plannedClock: F.clock)
        var action = PlanItem(title: F.title, origin: .omniFocus, planned: day, remoteID: F.action)
        let catalog = ActionFixture.catalog([parent, action], parents: [F.action: F.parent])
        let items = [local, child, parent, action]
        let active = try page(items, catalog: catalog)
        #expect(Set(active.tasks.keys) == [child.id, action.id])
        let counts = DayCapacityEngine.summarize(days: [day], items: items, catalog: catalog)
        #expect(counts[day]?.scheduledCount == active.tasks.count)
        child.status = .done
        child.completed = day
        action.planned = nil
        let resumed = try page([local, child, parent, action], catalog: catalog)
        #expect(Set(resumed.tasks.keys) == [child.id, action.id])
        #expect(resumed.tasks[child.id]?.item.status == .done)
        #expect(resumed.tasks[action.id]?.interval == nil)
    }

    @Test("双向同步共用叶任务校验，里程碑、只读来源、已关闭父任务和旧目录不会外发")
    func eligibility() throws {
        let milestone = PlanItem(title: F.title, planned: day, plannedClock: F.clock, milestone: true)
        let tagged = PlanItem(title: F.title, planned: day, tags: [ActionFixture.wait], plannedClock: F.clock)
        var settings = PlanCapacitySettings()
        settings.milestoneTagID = ActionFixture.wait.id
        let preferences = PlanPreferences(capacitySettings: settings)
        let parent = PlanItem(title: F.parent, origin: .omniFocus, status: .done, completed: day, remoteID: F.parent)
        let child = PlanItem(title: F.title, origin: .omniFocus, planned: day, remoteID: F.action, plannedClock: F.clock)
        let items = [milestone, tagged, parent, child]
        let catalog = ActionFixture.catalog([parent, child], parents: [F.action: F.parent])
        let result = try page(items, catalog: catalog, preferences: preferences)
        #expect(result.tasks.isEmpty)
        let access = Projection.Eligibility(items: items, catalog: catalog, settings: settings)
        for item in items { #expect(throws: Problem.self) { try access.check(item) } }
        var snapshot = ActionFixture.catalog([child])
        snapshot.displayOnly = [F.action]
        let protected = try page([child], catalog: snapshot)
        #expect(protected.tasks.isEmpty)
        snapshot.displayOnly = []
        snapshot.completionStates = nil
        let legacy = try page([child], catalog: snapshot)
        #expect(legacy.tasks.isEmpty)
    }

    @Test("已完成和取消的外部叶任务可核对关联，但禁止通过日历改期")
    func closedLeaves() throws {
        let done = PlanItem(title: F.title, origin: .omniFocus, status: .done, planned: day, completed: day,
                            remoteID: F.action, plannedClock: F.clock)
        let cancelled = PlanItem(title: F.title, origin: .omniFocus, status: .cancelled,
                                 planned: day, remoteID: F.inbox, plannedClock: F.clock)
        let items = [done, cancelled]
        let catalog = ActionFixture.catalog(items)
        let result = try page(items, catalog: catalog)
        #expect(Set(result.tasks.keys) == [done.id, cancelled.id])
        #expect(result.tasks[done.id]?.interval != nil)
        #expect(result.tasks[cancelled.id]?.interval == nil)
        let access = Projection.Eligibility(items: items, catalog: catalog, settings: .init())
        for item in items { #expect(throws: Problem.self) { try access.check(item) } }
    }

    @Test("只设截止日、未定时和已取消任务不产生时段，保留完成任务用于核对既有关联")
    func inactive() throws {
        let due = PlanItem(title: F.title, due: day)
        let untimed = PlanItem(title: F.title, planned: day)
        let cancelled = PlanItem(title: F.title, status: .cancelled, planned: day, plannedClock: F.clock)
        let done = PlanItem(title: F.title, status: .done, planned: day, completed: day, plannedClock: F.clock)
        let result = try page([due, untimed, cancelled, done])
        for row in [due, untimed, cancelled] {
            let value = try #require(result.tasks[row.id])
            #expect(value.interval == nil && !value.invalidTime)
        }
        #expect(result.tasks[done.id]?.item.status == .done)
        #expect(result.tasks[done.id]?.interval != nil)
        #expect(throws: Problem.self) { try page([done, done]) }
    }

    @Test("同一重复任务仅同步当前执行，历史副本和失联副本不进入结果")
    func occurrenceIdentity() throws {
        var row = remote
        row.reviewID = UUID()
        let past = PlanItem(reviewID: row.id, title: F.title, origin: .omniFocus, status: .done, planned: day,
                            completed: day, remoteID: F.prior, remotePlan: day)
        let missing = PlanItem(title: F.title, origin: .omniFocus, remoteID: F.inbox, missing: true)
        let data = try directory()
        let catalog = OmniCatalog(folders: data.folders, projects: data.projects,
            taskIDs: [F.action, F.prior], parents: [:], tags: [],
            plannedDates: [F.action: day, F.prior: day], displayOnly: [],
            completionStates: [F.action: .init(repeating: true, past: false, modified: nil),
                               F.prior: .init(repeating: true, past: true, modified: nil)])
        let result = try page([row, past, missing], catalog: catalog)
        #expect(Set(result.tasks.keys) == [row.reviewIdentity])
        #expect(result.tasks[row.id] == nil)
        row.reviewID = past.reviewIdentity
        #expect(throws: Problem.self) { try page([row, past], catalog: catalog) }
    }

    @Test("夏令时跳时、重复时刻及跨日只阻止相应任务，不改写其他时间")
    func civilTime() throws {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let spring = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let autumn = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 1)))
        let gap = PlanItem(title: F.title, planned: spring, plannedClock: PlanClock(hour: 2, minute: 30))
        let fold = PlanItem(title: F.title, planned: autumn, plannedClock: PlanClock(hour: 1, minute: 30))
        let overnight = PlanItem(title: F.title, planned: spring, plannedClock: PlanClock(hour: 23, minute: 55))
        let valid = PlanItem(title: F.title, planned: autumn, plannedClock: F.clock)
        let result = try page([gap, fold, overnight, valid], calendar: calendar)
        for row in [gap, fold, overnight] {
            let candidate = try #require(result.tasks[row.id])
            #expect(candidate.interval == nil && candidate.invalidTime)
        }
        #expect(result.tasks[valid.id]?.interval?.start == F.clock.exactDate(on: autumn, in: calendar.timeZone))
    }
}
