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
}
