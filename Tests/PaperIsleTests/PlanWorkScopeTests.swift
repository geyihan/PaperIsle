import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("工作范围规则和影响预览")
@MainActor
struct PlanWorkScopeTests {
    private typealias Scope = PlanWorkScope
    private enum Sample {
        static let start = "2026-12-14", finish = "2026-12-21"
        static let root = "library", north = "north", archive = "archive", empty = "empty"
        static let display = "展览", title = "整理样书", old = "old", new = "new", moved = "开幕"
        static let folder = "书店", alpha = "first", beta = "second", other = "other"
        static let extra = "补录", unknown = "unknown", bad = "bad/id", second = "待办"
        static let oldTag = "fiction", workKey = "workRules", limit = 1
        static let beforeBoundary: TimeInterval = -1
        static let folders: [OmniCatalog.Folder] = [
            .init(id: root, name: folder, parentID: nil),
            .init(id: north, name: display, parentID: root),
            .init(id: archive, name: display, parentID: north),
            .init(id: empty, name: title, parentID: root)
        ]
        static let project = PlanFacet(id: alpha, path: [folder, display, title])
        static let peer = PlanFacet(id: beta, path: [folder, display, display, title])
        static let base: [OmniCatalog.Project] = [
            .init(id: alpha, name: title, folderID: north),
            .init(id: beta, name: title, folderID: archive),
            .init(id: other, name: title, folderID: root),
            .init(id: root, name: title, folderID: nil)
        ]
        static let directory = OmniCatalog(folders: folders, projects: base, taskIDs: [], parents: [:],
                                           tags: [], plannedDates: [:], displayOnly: [])
        static let snapshot = OmniSnapshot(items: [], catalog: directory)
        static let invalidJSON = [
            #"{"includedFolders":["x","x"],"excludedFolders":[],"excludedProjects":[]}"#,
            #"{"includedFolders":[],"excludedFolders":[],"excludedProjects":[1]}"#,
            #"{"includedFolders":[],"excludedFolders":[]}"#
        ]
    }
    private typealias S = Sample

    private func isolated(_ run: (PlanStore, URL) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        try run(PlanStore(home: home), home)
    }

    @Test("空范围兼容旧设置，规则仅存稳定标识，重置后移除新字段")
    func legacy() throws {
        var prefs = PlanPreferences(group: .project, pinned: [S.oldTag])
        let data = try JSONEncoder().encode(prefs)
        #expect(!String(decoding: data, as: UTF8.self).contains(S.workKey))
        let old = try JSONDecoder().decode(PlanPreferences.self, from: data)
        #expect(!old.workScope.active)
        let open = try old.workScope.resolve(catalog: nil)
        #expect(open.allowsProject(nil) && open.allowsProject(S.alpha))
        prefs.workScope = Scope(includedFolders: [S.north], excludedProjects: [S.alpha])
        let encoded = try JSONEncoder().encode(prefs)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(S.title))
        #expect(try JSONDecoder().decode(PlanPreferences.self, from: encoded) == prefs)
        prefs.workScope = .init()
        #expect(prefs == old)
    }

    @Test("相交分支排除优先，保留导航祖先，空文件夹不扩大范围")
    func branches() throws {
        let rules = Scope(includedFolders: [S.north, S.empty], excludedFolders: [S.archive])
        let work = try rules.resolve(catalog: S.directory)
        #expect(work.allowsFolder(S.root) && work.allowsFolder(S.empty) && !work.allowsFolder(S.archive))
        #expect(work.allowsProject(S.alpha) && !work.allowsProject(S.beta))
        #expect(!work.allowsProject(S.other) && !work.allowsProject(S.root) && !work.allowsProject(nil))
        let empty = try Scope(includedFolders: [S.empty]).resolve(catalog: S.directory)
        #expect(!empty.unavailable && !empty.allowsProject(nil) && !empty.allowsProject(S.alpha))
        let blocked = try Scope(includedFolders: [S.north], excludedFolders: [S.root]).resolve(catalog: S.directory)
        #expect(!blocked.allowsFolder(S.north) && !blocked.allowsProject(S.alpha))
    }

    @Test("目录排除覆盖新项目，项目排除只按标识匹配，同名重建互不影响")
    func futureProjects() throws {
        let changed = OmniCatalog(folders: S.folders, projects: [
            .init(id: S.new, name: S.title, folderID: S.archive),
            .init(id: S.alpha, name: S.moved, folderID: S.root)
        ], taskIDs: [], parents: [:])
        let branch = try Scope(excludedFolders: [S.north]).resolve(catalog: changed)
        #expect(branch.allowsProject(nil) && !branch.allowsProject(S.new) && branch.allowsProject(S.alpha))
        let ids = try Scope(excludedProjects: [S.alpha, S.old]).resolve(catalog: nil)
        #expect(ids.allowsProject(S.new) && !ids.allowsProject(S.alpha) && !ids.allowsProject(S.old))
        for origin in PlanOrigin.allCases {
            #expect(!ids.includes(PlanItem(title: S.title, origin: origin, project: S.project)))
        }
    }

    @Test("目录丢失、非法循环、重复标识或超限时拒绝放宽")
    func badInputs() throws {
        for rules in [Scope(includedFolders: [S.unknown]), Scope(excludedFolders: [S.unknown])] {
            for catalog in [S.directory, nil] {
                let work = try rules.resolve(catalog: catalog)
                #expect(work.unavailable && !work.allowsProject(nil) && !work.allowsProject(S.other))
            }
        }
        let cycle = OmniCatalog(folders: [.init(id: S.north, name: S.title, parentID: S.north)],
                                projects: [], taskIDs: [], parents: [:])
        #expect(throws: Problem.self) { try Scope(includedFolders: [S.north]).resolve(catalog: cycle) }
        let ids = Set((0..<(PlanPolicy.maxPreferences + S.limit)).map(String.init))
        for scope in [Scope(includedFolders: [S.root], excludedFolders: [S.root]),
                      Scope(excludedProjects: [S.bad]), Scope(includedFolders: [""]),
                      Scope(excludedFolders: ids), Scope(excludedProjects: ids)] {
            #expect(throws: Problem.self) { try scope.validate() }
        }
        for text in S.invalidJSON {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(Scope.self, from: Data(text.utf8)) }
        }
    }

    @Test("预览区分本周计划与实际完成，提交和撤销保留快照、目录和本地原始任务")
    func previewAndUndo() throws {
        try isolated { store, home in
            let start = try WeekPolicy.decode(S.start)
            let now = try WeekPolicy.decode(S.finish).addingTimeInterval(S.beforeBoundary)
            try store.mergeSnapshot(S.snapshot, links: [], at: start)
            let rows = [
                PlanItem(title: S.title, status: .done, planned: start, completed: start, project: S.project),
                PlanItem(title: S.title, planned: start, project: S.peer),
                PlanItem(title: S.extra, status: .done, completed: start, extra: true, project: S.peer),
                PlanItem(title: S.second, status: .cancelled, planned: start, project: S.peer),
                PlanItem(title: S.title, planned: try WeekPolicy.decode(S.finish), project: S.project)
            ]
            for row in rows { try store.save(row, replacing: nil) }
            try store.saveWeek(start: start, notes: WeekNotes(summary: S.title), version: store.generation)
            let original = store.items, weeks = store.weeks
            let hidden = try GanttVisibility(hidden: [S.beta], hideCompleted: true).encoded()
            let input = Scope.Input(store: store, omniEnabled: true, hidden: hidden, now: now)
            #expect(input.initial == Scope())
            let draft = Scope(excludedProjects: [S.beta])
            let preview = try input.preview(draft)
            #expect(preview.before.planned == 2 && preview.before.unfinished == 1)
            #expect(preview.before.completed == 2 && preview.before.projects == 2)
            #expect(preview.after.planned == 1 && preview.after.unfinished == 0)
            #expect(preview.after.completed == 1 && preview.after.projects == 1)
            #expect(store.generation == input.version && store.preferences.workScope == input.initial)
            let undo = try input.apply(preview, to: store, omniEnabled: true, hidden: hidden, now: now)
            let disk = PlanStore(home: home)
            #expect(disk.preferences.workScope == draft && disk.catalog == S.directory)
            #expect(disk.items == original && disk.weeks == weeks && disk.lastSync == start)
            try undo.restore(in: store)
            #expect(PlanStore(home: home).preferences.workScope == input.initial)
            #expect(throws: Problem.self) { try undo.restore(in: store) }
        }
    }

    @Test("过期周次、变更的导入设置与其他窗口保存的计划阻止提交旧预览")
    func stale() throws {
        try isolated { store, home in
            let start = try WeekPolicy.decode(S.start), end = try WeekPolicy.decode(S.finish)
            let hidden = try GanttVisibility(hidden: [S.old]).encoded()
            let input = Scope.Input(store: store, omniEnabled: false, hidden: hidden, now: start)
            let draft = Scope(excludedProjects: [S.old])
            let p = try input.preview(draft)
            #expect(throws: Problem.self) { try input.apply(p, to: store, omniEnabled: false, hidden: hidden, now: end) }
            #expect(throws: Problem.self) { try input.apply(p, to: store, omniEnabled: false, hidden: "", now: start) }
            #expect(throws: Problem.self) { try input.preview(.init(excludedProjects: [S.unknown])) }
            let other = PlanStore(home: home)
            try other.save(PlanItem(title: S.title), replacing: nil)
            #expect(throws: Problem.self) { try input.apply(p, to: store, omniEnabled: false, hidden: hidden, now: start) }
            #expect(PlanStore(home: home).items == other.items && !store.preferences.workScope.active)
        }
    }

    @Test("完整同步新增和重建演练项目后仍按目录排除，移出后重新显示，保留失联副本")
    func refreshAndRestart() throws {
        try isolated { store, home in
            let start = try WeekPolicy.decode(S.start)
            try store.mergeSnapshot(S.snapshot, links: [], at: start)
            let initial = Scope.Input(store: store, omniEnabled: true, hidden: "", now: start)
            let rules = Scope(excludedFolders: [S.archive])
            let undo = try initial.apply(initial.preview(rules), to: store, omniEnabled: true, hidden: "", now: start)
            func snapshot(_ id: String, folder: String) -> OmniSnapshot {
                let project = OmniCatalog.Project(id: id, name: S.title, folderID: folder)
                let catalog = OmniCatalog(folders: S.folders, projects: [project], taskIDs: [id], parents: [:])
                let path = folder == S.archive ? S.peer.path : S.project.path
                let item = OmniPlanRecord(id: id, title: S.title, project: PlanFacet(id: id, path: path), tags: [],
                                          planned: start, due: nil, completed: start, status: .completed)
                return OmniSnapshot(items: [item], catalog: catalog)
            }
            let filter = PlanFilter(focus: start)
            for id in [S.old, S.new] {
                try store.mergeSnapshot(snapshot(id, folder: S.archive), links: [], at: start)
                let reload = PlanStore(home: home)
                #expect(reload.preferences.workScope == rules)
                #expect(reload.items.filter { !$0.missing }.map(\.remoteID) == [id])
                let page = try PlanProjection.make(items: reload.items, preferences: reload.preferences,
                                                   filter: filter, catalog: reload.catalog)
                #expect(page.rows.isEmpty && page.stats.total == 0)
                let catalog = try #require(reload.catalog)
                let week = try WorkWeek.make(items: reload.items, catalog: catalog, filter: .init(),
                                             start: start, now: start, workScope: reload.preferences.workScope)
                #expect(week.completed.isEmpty && week.stats.total == 0)
            }
            #expect(throws: Problem.self) { try undo.restore(in: store) }
            try store.mergeSnapshot(snapshot(S.new, folder: S.north), links: [], at: start)
            let visible = try PlanProjection.make(items: store.items, preferences: store.preferences,
                                                  filter: filter, catalog: store.catalog)
            #expect(visible.rows.map(\.remoteID) == [S.new])
            #expect(store.items.filter(\.missing).map(\.remoteID) == [S.old])
        }
    }

    @Test("失效文件夹可清空，清空后撤销受新版本保护")
    func recover() throws {
        try isolated { store, _ in
            var prefs = store.preferences
            prefs.workScope = .init(includedFolders: [S.old])
            try store.configure(prefs)
            let input = Scope.Input(store: store, omniEnabled: false, hidden: "")
            let options = try input.directory()
            #expect(options.folders.first?.id == S.old && options.folders.first?.available == false)
            let preview = try input.preview(.init())
            #expect(preview.before.unavailable && !preview.after.unavailable)
            let undo = try input.apply(preview, to: store, omniEnabled: false, hidden: "")
            try store.save(PlanItem(title: S.title), replacing: nil)
            #expect(throws: Problem.self) { try undo.restore(in: store) }
            #expect(!store.preferences.workScope.active)
        }
    }

    @Test("新建入口限制本地和外部项目选择，排除模式保留收件箱，指定范围时禁止无项目")
    func creation() throws {
        let request = PlanCreationRequest(version: UUID(), day: nil)
        var prefs = PlanPreferences()
        prefs.workScope = .init(excludedFolders: [S.archive])
        let partial = try request.resolve(items: [], preferences: prefs, catalog: S.directory, enabled: true)
        #expect(!partial.local.projects.contains { $0.id == S.beta })
        let remote = try #require(partial.omni)
        #expect(!remote.requiresProject && !remote.projects.contains { $0.id == S.beta })
        prefs.workScope = .init(includedFolders: [S.north], excludedProjects: [S.beta])
        let limited = try request.resolve(items: [], preferences: prefs, catalog: S.directory, enabled: true)
        #expect(limited.local.requiresProject && limited.local.item.project?.id == S.alpha)
        #expect(limited.omni?.projects.map(\.id) == [S.alpha])
        var bad = request
        bad.projectID = S.beta
        #expect(throws: Problem.self) {
            try bad.resolve(items: [], preferences: prefs, catalog: S.directory, enabled: true)
        }
        let outside = PlanItem(title: S.title, project: S.peer)
        var selection = PlanFilter()
        #expect(try !selection.revealCreated(outside, catalog: S.directory, items: [outside], preferences: prefs))
    }
}
