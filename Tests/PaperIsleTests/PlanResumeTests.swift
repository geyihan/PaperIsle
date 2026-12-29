import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("按实际记录继续上次未完成的任务")
struct PlanResumeTests {
    private enum Fixture {
        static let monday = "2026-12-28", example = "示例章节练习", note = "已读到第二节，下次核对例题"
        static let project = "示例项目", tag = "示例标签"
        static let remote = "remoteExercise", folder = "sampleFolder", folderTitle = "示例范围"
        static let projectID = "sampleProject", estimate = 90
        static let earlier = 1, middle = 3, recent = 6, last = 8, future = 10
        static let units = PlanWorkPolicy.secondsPerMinute
    }

    private let monday, previous: Date
    private var filter: PlanFilter { .init(scope: .week, focus: monday) }

    init() throws {
        let start = try WeekPolicy.decode(Fixture.monday)
        monday = start
        previous = try #require(WeekPolicy.shift(start, by: WeekPolicy.prior))
    }

    private func span(_ minute: Int, on day: Date? = nil) -> PlanWorkSpan {
        let start = (day ?? previous).addingTimeInterval(TimeInterval(minute * Fixture.units))
        return PlanWorkSpan(start: start, end: start.addingTimeInterval(TimeInterval(Fixture.units)))
    }

    private func logged(_ minute: Int) throws -> PlanItem {
        var item = PlanItem(title: Fixture.example)
        try item.recordWork(.init(kind: .manual, spans: [span(minute)]))
        return item
    }

    @Test("重复标识或已隐藏的筛选不允许恢复其他任务")
    func rejectStaleSelection() throws {
        let item = try logged(Fixture.earlier)
        let tag = try PlanFacet.local(Fixture.tag)
        var stale = filter
        stale.selected = [tag.id]
        #expect(throws: Problem.self) {
            try PlanResume.latest(in: [item], preferences: .init(hidden: [tag.id]), filter: stale,
                                  omniEnabled: false, now: monday)
        }
        #expect(throws: Problem.self) {
            try PlanResume.latest(in: [item, item], preferences: .init(), filter: filter,
                                  omniEnabled: false, now: monday)
        }
    }

    @Test("跨周按最后执行结束点排序，暂停不计，补录更早时段不会抢占，也不重复累计")
    func backfilled() throws {
        var task = PlanItem(title: Fixture.example, status: .doing, planned: previous,
                            note: Fixture.note, estimatedMinutes: Fixture.estimate, actualMinutes: Fixture.earlier)
        let latest = span(Fixture.recent)
        let session = PlanWorkSession(kind: .focus, spans: [span(Fixture.middle), latest])
        try task.recordWork(session)
        try task.recordWork(.init(kind: .manual, spans: [span(Fixture.earlier)]))
        let recent = try logged(Fixture.middle + Fixture.earlier)
        let rows = [task, recent]
        try PlanWorkLog.validate(rows)
        let result = try #require(try PlanResume.latest(in: rows, preferences: .init(), filter: filter,
                                                        omniEnabled: false, now: monday))
        #expect(result.item == task)
        #expect(result.endedAt == latest.end)
        #expect(result.lastSeconds == session.seconds)
        #expect(result.totalSeconds == (session.spans.count + Fixture.earlier + Fixture.earlier) * Fixture.units)
        #expect(result.item.actualSeconds == result.totalSeconds)
    }

    @Test("没有日期的旧累计、未来记录、已完成、已取消和失联任务不能提供继续入口")
    func ineligible() throws {
        var undated = PlanItem(title: Fixture.example, actualMinutes: Fixture.estimate)
        try undated.recordWork(.init(kind: .focus, spans: [], undatedSeconds: Fixture.units))
        var scheduled = PlanItem(title: Fixture.example, planned: monday)
        try scheduled.recordWork(.init(kind: .manual, spans: [span(Fixture.future, on: monday)]))
        var done = try logged(Fixture.middle)
        done.status = .done
        done.completed = monday
        var cancelled = try logged(Fixture.recent)
        cancelled.status = .cancelled
        var missing = try logged(Fixture.last)
        missing.origin = .omniFocus
        missing.remoteID = Fixture.remote
        missing.missing = true
        let rows = [undated, scheduled, done, cancelled, missing]
        let result = try PlanResume.latest(in: rows, preferences: .init(), filter: filter,
                                           omniEnabled: true, now: monday)
        #expect(result == nil)
    }

    @Test("项目、标签、补充资料所属知识库和依赖阻塞都沿用计划中心的筛选")
    func filterSelection() throws {
        let project = try PlanFacet.local(Fixture.project), tag = try PlanFacet.local(Fixture.tag)
        let key = EntryKey(library: UUID(), document: UUID())
        var task = try logged(Fixture.earlier)
        task.project = project
        task.tags = [tag]
        try task.appendMaterials([.init(key: key, anchor: nil)])
        let other = try logged(Fixture.recent)
        let items = [task, other]
        let choices: [(PlanGroup, String)] = [(.project, project.id), (.tag, tag.id), (.library, key.library.uuidString)]
        for (group, selected) in choices {
            var choice = filter
            choice.selected = [selected]
            let latest = try PlanResume.latest(in: items, preferences: .init(group: group), filter: choice,
                                               omniEnabled: false, now: monday)
            #expect(latest?.item.id == task.id)
        }
        var visible = filter
        visible.hideUnavailable = true
        let edge = PlanDependency(predecessorID: task.id, successorID: other.id)
        let latest = try PlanResume.latest(in: items, preferences: .init(), filter: visible,
                                           dependencies: [edge], omniEnabled: false, now: monday)
        #expect(latest?.item.id == task.id)
    }

    @Test("最近进展所属项目关闭或消失后，继续上次回退到当前范围内仍可记录的任务")
    func closedProjectFallback() throws {
        let project = OmniCatalog.Project(id: Fixture.projectID, name: Fixture.project, folderID: nil)
        var remote = PlanItem(title: Fixture.example)
        remote.origin = .omniFocus
        remote.remoteID = Fixture.remote
        remote.project = PlanFacet(id: project.id, path: [project.name])
        let latest = try PlanProgressRequest(item: remote, version: UUID()).applying(
            summary: Fixture.note, next: "", session: nil, editing: nil, now: monday)
        let local = try logged(Fixture.middle)
        func resume(_ projects: [OmniCatalog.Project], rows: [PlanItem]) throws -> PlanItem? {
            let catalog = OmniCatalog(folders: [], projects: projects, taskIDs: [Fixture.remote], parents: [:])
            return try PlanResume.latest(in: rows, preferences: .init(), filter: filter,
                                         catalog: catalog, omniEnabled: true, now: monday)?.item
        }
        let rows = [local, latest]
        #expect(try resume([project], rows: rows) == latest)
        for status in [OmniCatalog.ProjectStatus.done, .dropped] {
            var closed = project
            closed.status = status
            #expect(try resume([closed], rows: rows) == local)
            #expect(try resume([closed], rows: [latest]) == nil)
        }
        #expect(try resume([], rows: rows) == local)
    }

    @Test("禁用扩展排除远端任务，所选客户目录失效不回退到全部")
    func customerScope() throws {
        let folder = OmniCatalog.Folder(id: Fixture.folder, name: Fixture.folderTitle, parentID: nil)
        let project = OmniCatalog.Project(id: Fixture.projectID, name: Fixture.project, folderID: folder.id)
        let directory = OmniCatalog(folders: [folder], projects: [project], taskIDs: [Fixture.remote], parents: [:])
        var remote = try logged(Fixture.recent)
        remote.origin = .omniFocus
        remote.remoteID = Fixture.remote
        remote.project = PlanFacet(id: project.id, path: [folder.name, project.name])
        let local = try logged(Fixture.middle)
        let rows = [remote, local]
        let disabled = try PlanResume.latest(in: rows, preferences: .init(), filter: filter, catalog: directory,
                                             omniEnabled: false, now: monday)
        #expect(disabled?.item.id == local.id)
        var localOnly = filter
        localOnly.source = .local
        let scoped = try PlanResume.latest(in: rows, preferences: .init(), filter: localOnly, catalog: directory,
                                           omniEnabled: true, now: monday)
        #expect(scoped?.item.id == local.id)
        var selected = filter
        selected.customer = .init(folderID: folder.id)
        let enabled = try PlanResume.latest(in: rows, preferences: .init(), filter: selected, catalog: directory,
                                            omniEnabled: true, now: monday)
        #expect(enabled?.item.id == remote.id)
        #expect(throws: Problem.self) {
            try PlanResume.latest(in: rows, preferences: .init(), filter: selected, catalog: directory,
                                  omniEnabled: false, now: monday)
        }
    }

    @Test("按项目标识各取最近一项，文字和用时按发生时间倒序，未归组只出现一次")
    func recentProjects() throws {
        let study = try PlanFacet.local(Fixture.project), work = try PlanFacet.local(Fixture.folderTitle)
        var old = try logged(Fixture.earlier)
        old.project = study
        var recent = try logged(Fixture.recent)
        recent.project = study
        let written = try PlanProgressRequest(item: .init(title: Fixture.example, project: work), version: UUID())
            .applying(summary: Fixture.note, next: Fixture.tag, session: nil, editing: nil, now: monday)
        let inbox = try logged(Fixture.middle), later = try logged(Fixture.last)
        let tasks = [old, inbox, recent, later, written]
        let result = try PlanResume.byProject(in: tasks, preferences: .init(), filter: filter,
                                              omniEnabled: false, now: monday)
        #expect(result.map(\.item) == [written, later, recent])
        #expect(result.map(\.projectLabel) == [work.fullName, PlanGroup.project.unassigned, study.fullName])
        #expect(result.first?.progress?.next == Fixture.tag)
        #expect(result.first?.totalSeconds == .zero)
        #expect(result.last?.lastSeconds == Fixture.units)
        let subset = try PlanResume.byProject(in: tasks, preferences: .init(), filter: filter,
                                              omniEnabled: false, now: monday, allowedIDs: [old.id])
        #expect(subset.map(\.item) == [old])
        let empty = try PlanResume.byProject(in: tasks, preferences: .init(), filter: filter,
                                             omniEnabled: false, now: monday, allowedIDs: [])
        #expect(empty.isEmpty)
    }

    @Test("同一时刻保留原顺序，不显示时钟回拨后位于未来的进展")
    func tieAndClockRollback() throws {
        func entry(_ task: PlanItem, text: String, date: Date) throws -> PlanItem {
            try PlanProgressRequest(item: task, version: UUID()).applying(
                summary: text, next: "", session: nil, editing: nil, now: date)
        }
        let original = try entry(.init(title: Fixture.project), text: Fixture.note, date: previous)
        let future = try entry(original, text: Fixture.tag, date: span(Fixture.future, on: monday).end)
        let other = try entry(.init(title: Fixture.tag, project: try .local(Fixture.project)),
                              text: Fixture.example, date: previous)
        let tie = try entry(.init(title: Fixture.example), text: Fixture.example, date: previous)
        let result = try PlanResume.byProject(in: [future, other, tie], preferences: .init(), filter: filter,
                                              omniEnabled: false, now: monday)
        #expect(result.map(\.item) == [future, other])
        #expect(result.first?.progress?.summary == Fixture.note)
        #expect(result.first?.endedAt == previous)
    }

    @Test("待同步的跨来源项目回退本机进展，已消失的外部任务不恢复")
    func pendingRefresh() throws {
        let project = OmniCatalog.Project(id: Fixture.projectID, name: Fixture.project, folderID: nil)
        let facet = PlanFacet(id: project.id, path: [project.name])
        var local = try logged(Fixture.earlier)
        local.project = facet
        var remote = try logged(Fixture.recent)
        remote.origin = .omniFocus
        remote.project = facet
        remote.remoteID = Fixture.remote
        func result(_ taskIDs: [String], pending: Bool) throws -> [PlanItem] {
            let catalog = OmniCatalog(folders: [], projects: [project], taskIDs: taskIDs, parents: [:])
            return try PlanResume.byProject(in: [local, remote], preferences: .init(), filter: filter,
                                            catalog: catalog, omniEnabled: true, now: monday, pending: pending).map(\.item)
        }
        #expect(try result([Fixture.remote], pending: false) == [remote])
        #expect(try result([Fixture.remote], pending: true) == [local])
        #expect(try result([], pending: false) == [local])
    }

    @Test("今日项目与标签筛选保留昨日未排期任务，当前搜索无匹配不能回退全部")
    func personalResumeScope() throws {
        let project = try PlanFacet.local(Fixture.project)
        let tag = try PlanFacet.local(Fixture.tag)
        var selected = try logged(Fixture.earlier)
        selected.project = project
        selected.tags = [tag]
        var newer = try logged(Fixture.middle)
        newer.project = project
        let inbox = try logged(Fixture.last)
        let rows = [inbox, newer, selected]
        let preferences = PlanPreferences()
        let query = PlanFilter(scope: .day, focus: monday, source: .local)
        func result(_ filter: OmniTodayIndex.Filter) throws -> [PlanItem] {
            let ids = try PlanResume.matchingToday(filter, items: rows, preferences: preferences,
                                                   filter: query, catalog: nil, enabled: false)
            return try PlanResume.byProject(in: rows, preferences: preferences, filter: query,
                                            omniEnabled: false, now: monday, allowedIDs: ids).map(\.item)
        }
        #expect(try result(.init(project: .project(project.id), tag: .tag(tag.id))) == [selected])
        #expect(try result(.init(query: Fixture.tag)) == [selected])
        #expect(try result(.init(query: Fixture.project)) == [newer])
        #expect(try result(.init(project: .inbox)) == [inbox])
        #expect(try result(.init(query: Fixture.folderTitle)).isEmpty)
        #expect(throws: Problem.self) { try result(.init(tag: .tag(Fixture.folder))) }
        #expect(throws: Problem.self) { try result(.init(folderID: Fixture.folder)) }
    }

    @Test("客户最近推进按真实目录和来源判断，工作范围失效或切换来源时不复用旧结果")
    func customerResumeScope() throws {
        let folder = OmniCatalog.Folder(id: Fixture.folder, name: Fixture.folderTitle, parentID: nil)
        let project = OmniCatalog.Project(id: Fixture.projectID, name: Fixture.project, folderID: folder.id)
        let catalog = OmniCatalog(folders: [folder], projects: [project], taskIDs: [Fixture.remote], parents: [:])
        let facet = PlanFacet(id: project.id, path: [folder.name, project.name])
        var local = try logged(Fixture.middle)
        local.project = facet
        var remote = try logged(Fixture.earlier)
        remote.origin = .omniFocus
        remote.remoteID = Fixture.remote
        remote.project = facet
        let unrelated = try logged(Fixture.last)
        let rows = [local, remote, unrelated]
        func ids(_ source: CustomerSources, active: CustomerSources, enabled: Bool = true) throws -> Set<UUID> {
            let scope = OmniCustomerScope(folderID: folder.id, projectID: project.id, sources: active)
            let filter = PlanFilter(scope: .day, focus: monday, source: active.planOrigin, customer: scope)
            let today = OmniTodayIndex.Filter(project: .project(project.id), folderID: folder.id, sources: source)
            return try PlanResume.matchingToday(today, items: rows, preferences: .init(), filter: filter,
                                                catalog: catalog, enabled: enabled)
        }
        #expect(try ids(.omni, active: .omni) == [remote.id])
        #expect(try ids(.all, active: .all) == [remote.id, local.id])
        #expect(throws: Problem.self) { try ids(.all, active: .omni) }
        #expect(throws: Problem.self) { try ids(.omni, active: .omni, enabled: false) }
    }

    @Test("接着做保留来源与精确分组，组合筛选无法带入专注时沿用任务进展页")
    func focusScope() throws {
        let project = try PlanFacet.local(Fixture.project), tag = try PlanFacet.local(Fixture.tag)
        let base = PlanFilter(scope: .day, focus: monday, source: .local)
        let group = PlanPreferences(group: .project)
        var today = OmniTodayIndex.Filter(project: .project(project.id))
        let result = try #require(PlanResume.focusFilter(base, today: today, preferences: group))
        #expect(result.selected == [project.id] && result.source == base.source)
        today.tag = .tag(tag.id)
        #expect(PlanResume.focusFilter(base, today: today, preferences: group) == nil)
        let tags = PlanPreferences(group: .tag)
        today.project = .all
        #expect(PlanResume.focusFilter(base, today: today, preferences: tags) == nil)
        today.tag = .untagged
        #expect(PlanResume.focusFilter(base, today: today, preferences: tags) == nil)
        today.tag = .all
        today.query = Fixture.example
        #expect(PlanResume.focusFilter(base, today: today, preferences: tags) == nil)
        #expect(PlanResume.focusFilter(result, today: nil, preferences: group) == result)
    }

    @Test("个人标签筛选只保留父任务时，接着做不能从专注栏显示未匹配的子任务")
    func personalTagDoesNotExpandChildren() throws {
        let tag = try PlanFacet.local(Fixture.tag)
        var parent = try logged(Fixture.earlier)
        parent.tags = [tag]
        var child = try logged(Fixture.recent)
        child.localParentID = parent.id
        let preferences = PlanPreferences(group: .tag)
        let base = PlanFilter(scope: .day, focus: monday, source: .local)
        let today = OmniTodayIndex.Filter(tag: .tag(tag.id))
        let ids = try PlanResume.matchingToday(today, items: [parent, child], preferences: preferences,
                                               filter: base, catalog: nil, enabled: false)
        #expect(ids == [parent.id])
        #expect(PlanResume.focusFilter(base, today: today, preferences: preferences) == nil)
    }

    @Test("日历按标签、知识库或可用性收窄时留在进展页，客户的精确标签可进入专注")
    func focusChildrenScope() throws {
        let tag = try PlanFacet.local(Fixture.tag)
        let tags = PlanPreferences(group: .tag)
        var choice = filter
        choice.selected = [tag.id]
        #expect(PlanResume.focusFilter(choice, today: nil, preferences: tags) == nil)
        choice.selected = [UUID().uuidString]
        #expect(PlanResume.focusFilter(choice, today: nil, preferences: .init(group: .library)) == nil)
        choice.selected.removeAll()
        choice.hideUnavailable = true
        #expect(PlanResume.focusFilter(choice, today: nil, preferences: tags) == nil)
        let customer = OmniCustomerScope(folderID: Fixture.folder, tagID: tag.id, sources: .all)
        let scoped = PlanFilter(scope: .day, focus: monday, customer: customer)
        let today = OmniTodayIndex.Filter(customer: customer)
        #expect(PlanResume.focusFilter(scoped, today: today, preferences: tags) == scoped)
        #expect(PlanResume.focusFilter(scoped, today: nil, preferences: tags) == scoped)
    }

    @Test("确认未执行的系统记录不挤掉用户的下一步，未开始任务不会凭空进入最近推进")
    func skippedReservation() throws {
        let part = PlanSchedulePart(day: previous, clock: .init(hour: Fixture.future, minute: .zero),
                                    minutes: Fixture.estimate)
        func skip(_ task: PlanItem) throws -> PlanItem {
            try PlanProgressRequest(item: task, version: UUID()).applying(
                summary: "", next: Fixture.example, session: nil, editing: nil, now: monday, reviewedPart: part)
        }
        let task = PlanItem(title: Fixture.example, estimatedMinutes: Fixture.estimate)
        let empty = try skip(task)
        let list = try PlanResume.byProject(in: [empty], preferences: .init(), filter: filter,
                                            omniEnabled: false, now: monday)
        #expect(list.isEmpty)
        let earlier = try PlanProgressRequest(item: task, version: UUID()).applying(
            summary: "", next: Fixture.note, session: nil, editing: nil, now: previous)
        let updated = try skip(earlier)
        let result = try #require(try PlanResume.latest(in: [updated], preferences: .init(), filter: filter,
                                                       omniEnabled: false, now: monday))
        #expect(result.endedAt == previous && result.totalSeconds == .zero)
        #expect(result.item.latestProgress?.next == Fixture.note)
    }
}
