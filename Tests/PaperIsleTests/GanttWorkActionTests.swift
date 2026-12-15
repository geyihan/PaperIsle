import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("甘特图项目菜单与工作范围")
struct GanttWorkActionTests {
    private enum Sample {
        static let week = "2026-12-14", title = "准备展台", name = "书展"
        static let root = "root", current = "branch", other = "neighbor", folder = "图书"
        static let project = "alpha", namesake = "beta", loose = "loose", old = "archived"
        static let missing = "missing", invalid = "bad/id"
        static let directory = OmniCatalog(folders: [
            .init(id: root, name: folder, parentID: nil),
            .init(id: current, name: folder, parentID: root),
            .init(id: other, name: folder, parentID: root)
        ], projects: [
            .init(id: project, name: name, folderID: current),
            .init(id: namesake, name: name, folderID: other),
            .init(id: loose, name: name, folderID: nil)
        ], taskIDs: [], parents: [:])
    }
    private typealias S = Sample
    private typealias Action = GanttWorkAction

    private func listing(catalog: OmniCatalog? = S.directory, scope: PlanWorkScope = .init(),
                         selection: GanttSelection = .init(), visibility: GanttVisibility = .init()) throws -> GanttListing {
        let day = try WeekPolicy.decode(S.week)
        let period = try GanttPeriod(focus: day, zoom: .day, now: day)
        let tasks = [S.project, S.namesake, S.loose].map {
            PlanItem(title: S.title, planned: day, project: .init(id: $0, path: [S.old, S.name]))
        } + [PlanItem(title: S.title, planned: day)]
        let projection = try GanttProjection.make(items: tasks, catalog: catalog,
                                                  preferences: .init(workRules: scope), filter: .init(focus: day),
                                                  interval: period.interval, now: day)
        return try GanttListing(period: period, projection: projection, selection: selection, visibility: visibility)
    }

    @Test("只读预览和排除项目针对同一 ID，保留已有范围与甘特图显示设置")
    func project() throws {
        let initial = PlanWorkScope(includedFolders: [S.root], excludedProjects: [S.old])
        let visibility = GanttVisibility(hidden: [S.namesake], hideCompleted: true)
        let visible = try listing(scope: initial, selection: .init(folded: [S.project]), visibility: visibility)
        for action in [Action.project, .preview] {
            let next = try action.proposal(for: S.project, in: visible, initial: initial)
            #expect(next.confirmFolder == nil)
            #expect(next.draft == PlanWorkScope(includedFolders: [S.root], excludedProjects: [S.old, S.project]))
            let work = try next.draft.resolve(catalog: S.directory)
            #expect(!work.allowsProject(S.project) && work.allowsProject(S.namesake))
        }
        #expect(visible.visibility == visibility)
    }

    @Test("旧任务路径与同名目录不会改变直属文件夹，排除需要确认该目录 ID")
    func directFolder() throws {
        let initial = PlanWorkScope(includedFolders: [S.root])
        let visible = try listing(scope: initial)
        let next = try Action.folder.proposal(for: S.project, in: visible, initial: initial)
        #expect(next.confirmFolder == S.current)
        #expect(next.draft == PlanWorkScope(includedFolders: [S.root], excludedFolders: [S.current]))
        let work = try next.draft.resolve(catalog: S.directory)
        #expect(!work.allowsProject(S.project) && work.allowsProject(S.namesake))
        #expect(work.allowsFolder(S.root) && !work.allowsFolder(S.current))
    }

    @Test("缺失目录、无所属文件夹和显式纳入时拒绝排除文件夹")
    func folderGuards() throws {
        let restricted = PlanWorkScope(includedFolders: [S.current])
        let filtered = try listing(scope: restricted)
        let loose = try listing()
        let offline = try listing(catalog: nil)
        #expect(throws: Problem.self) { try Action.folder.proposal(for: S.project, in: filtered, initial: restricted) }
        #expect(throws: Problem.self) { try Action.folder.proposal(for: S.loose, in: loose, initial: .init()) }
        #expect(throws: Problem.self) { try Action.folder.proposal(for: S.project, in: offline, initial: .init()) }
        let next = try Action.project.proposal(for: S.project, in: offline, initial: .init())
        #expect(next.draft.excludedProjects == [S.project])
    }

    @Test("未选、隐藏、未分组和非法项目不可通过缓存菜单排除，拒绝超限草稿")
    func rejectsForeignRows() throws {
        let visible = try listing(selection: .init(projects: [S.project]), visibility: .init(hidden: [S.loose]))
        #expect(visible.buckets.contains { $0.id == S.namesake })
        let unassigned = GanttProjection.unassignedKey(for: .local)
        for id in [S.invalid, S.missing, unassigned, S.loose, S.namesake] {
            #expect(throws: Problem.self) { try Action.project.proposal(for: id, in: visible, initial: .init()) }
        }
        let full = PlanWorkScope(excludedProjects: Set((Int.zero..<PlanPolicy.maxPreferences).map(String.init)))
        #expect(throws: Problem.self) { try Action.project.proposal(for: S.project, in: visible, initial: full) }
    }
}
