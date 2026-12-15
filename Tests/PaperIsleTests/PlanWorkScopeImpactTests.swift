import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("工作范围跨周与甘特图影响")
@MainActor
struct PlanWorkScopeImpactTests {
    private typealias Scope = PlanWorkScope
    private typealias Context = Scope.GanttContext
    private enum S {
        static let monday = "2026-12-28", following = "2027-01-04", later = "2027-01-11"
        static let root = "root", child = "child", test = "演练", hall = "会场", title = "整理书单"
        static let first = PlanFacet(id: "first", path: [test, hall, title])
        static let other = PlanFacet(id: "other", path: [title])
        static let invalid = "bad/id", keep = 5, hide = 2
        static let project = Scope(excludedProjects: [first.id])
        static let branch = Scope(excludedFolders: [root])
        static let catalog = OmniCatalog(folders: [
            .init(id: root, name: test, parentID: nil), .init(id: child, name: hall, parentID: root)
        ], projects: [
            .init(id: first.id, name: title, folderID: child), .init(id: other.id, name: title, folderID: nil)
        ], taskIDs: [], parents: [:], tags: [], plannedDates: [:], displayOnly: [])
    }

    private func isolated(_ body: (PlanStore, Date, Date, Date) throws -> Void) throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: home) }
        let start = try WeekPolicy.decode(S.monday)
        let store = PlanStore(home: home)
        try store.mergeSnapshot(.init(items: [], catalog: S.catalog), links: [], at: start)
        try body(store, start, WeekPolicy.decode(S.following), WeekPolicy.decode(S.later))
    }

    @Test("跨年下周才出现的项目在本周计划数不变时仍能预览甘特图减少及具体排除分支")
    func nextWeek() throws {
        try isolated { store, start, next, end in
            let keep = (0..<S.keep).map { _ in PlanItem(title: S.title, planned: start, project: S.other) }
            let hide = (0..<S.hide).map { _ in PlanItem(title: S.title, planned: next, project: S.first) }
            let later = PlanItem(title: S.title, planned: end, project: S.first)
            let cancelled = PlanItem(title: S.title, status: .cancelled, planned: start, project: S.first)
            for row in keep + hide + [later, cancelled] { try store.save(row, replacing: nil) }
            let gantt = Context(filter: .init(focus: start), zoom: .day, selection: .init())
            let input = Scope.Input(store: store, omniEnabled: true, hidden: "", now: start,
                                    gantt: gantt, proposed: S.branch)
            let p = try input.preview(#require(input.proposed))
            #expect(p.before.planned == S.keep && p.after.planned == S.keep)
            #expect(p.impact.current.total == 0 && p.impact.next.hidden == S.hide)
            let chart = try #require(p.impact.chart)
            #expect(chart.before.tasks == S.keep + S.hide && chart.after.tasks == S.keep)
            #expect(chart.before.projects == 2 && chart.after.projects == 1)
            let group = try #require(chart.groups.first)
            #expect(group.id == S.first.id && group.direction == .hide)
            #expect(Set(group.entries.map(\.id)) == Set(hide.map(\.id)))
            #expect(Set(p.impact.groups.flatMap(\.entries).map(\.id)) == Set((hide + [later]).map(\.id)))
            guard case .folder(let choice) = group.cause else { Issue.record("未识别排除分支"); return }
            #expect(choice.id == S.root && choice.title == S.test)
            #expect(store.generation == input.version && !store.preferences.workScope.active)
        }
    }

    @Test("同周计划和完成去重，交换排除项目分别列出恢复和隐藏，未排期只计入全时段")
    func swap() throws {
        try isolated { store, start, next, _ in
            let done = PlanItem(title: S.title, status: .done, planned: start, completed: start, project: S.first)
            let peer = PlanItem(title: S.title, planned: start, project: S.other)
            let undated = PlanItem(title: S.hall, project: S.other)
            let future = PlanItem(title: S.title, planned: next, project: S.first)
            for row in [done, peer, undated, future] { try store.save(row, replacing: nil) }
            try store.configure(.init(workRules: S.project))
            let input = Scope.Input(store: store, omniEnabled: true, hidden: "", now: start)
            let p = try input.preview(.init(excludedProjects: [S.other.id]))
            #expect(p.impact.chart == nil)
            #expect(p.impact.current.hidden == 1 && p.impact.current.restored == 1)
            #expect(p.impact.next.hidden == 0 && p.impact.next.restored == 1)
            #expect(p.impact.total.hidden == 2 && p.impact.total.restored == 2)
            let restored = try #require(p.impact.groups.first { $0.direction == .restore })
            #expect(restored.id == S.first.id)
            guard case .project = restored.cause else { Issue.record("未识别原项目排除规则"); return }
        }
    }

    @Test("保留手动隐藏、已完成隐藏、项目选择、折叠与来源筛选，分组变化可独立于任务行")
    func displayOptions() throws {
        try isolated { store, start, _, _ in
            let done = PlanItem(title: S.title, status: .done, planned: start, completed: start, project: S.first)
            let other = PlanItem(title: S.hall, planned: start, project: S.other)
            for row in [done, other] { try store.save(row, replacing: nil) }
            @MainActor
            func chart(_ options: GanttVisibility = .init(), selection: GanttSelection = .init(),
                       source: PlanOrigin? = nil) throws -> Scope.Impact.Chart {
                let filter = PlanFilter(focus: start, source: source)
                let context = Context(filter: filter, zoom: .day, selection: selection)
                let input = Scope.Input(store: store, omniEnabled: true, hidden: try options.encoded(),
                                        now: start, gantt: context)
                let impact = try input.preview(S.project).impact
                #expect(impact.current.hidden == 1)
                return try #require(impact.chart)
            }
            let filtered = try [chart(.init(hidden: [S.first.id])), chart(.init(hideCompleted: true)),
                                chart(selection: .init(projects: [S.other.id])), chart(source: .omniFocus)]
            for page in filtered {
                #expect(page.groups.isEmpty && page.before.tasks == page.after.tasks)
            }
            let folded = try chart(selection: .init(folded: [S.first.id]))
            #expect(folded.before.tasks == 1 && folded.after.tasks == 1)
            #expect(folded.groups.first?.id == S.first.id && folded.groups.first?.entries.isEmpty == true)
        }
    }

    @Test("客户筛选与工作范围冲突时不扩大，取消排除预览后可恢复原客户")
    func customer() throws {
        try isolated { store, start, _, _ in
            for project in [S.first, S.other] {
                try store.save(PlanItem(title: S.title, planned: start, project: project), replacing: nil)
            }
            let filter = PlanFilter(focus: start, customer: .init(folderID: S.child, sources: .all))
            let gantt = Context(filter: filter, zoom: .week, selection: .init())
            let input = Scope.Input(store: store, omniEnabled: true, hidden: "", now: start, gantt: gantt)
            let preview = try input.preview(S.branch)
            let chart = try #require(preview.impact.chart)
            #expect(chart.before.tasks == 1 && chart.after.unavailable)
            #expect(chart.groups.map(\.id) == [S.first.id])
            _ = try input.apply(preview, to: store, omniEnabled: true, hidden: "", now: start, gantt: gantt)
            let second = Scope.Input(store: store, omniEnabled: true, hidden: "", now: start, gantt: gantt)
            let restored = try second.preview(.init())
            let visible = try #require(restored.impact.chart)
            #expect(visible.before.unavailable && visible.after.tasks == 1)
            #expect(visible.groups.first?.direction == .restore)
        }
    }

    @Test("截止跨度、无日期任务与时段右边界复用甘特图逻辑，周月缩放使用实际焦点")
    func period() throws {
        try isolated { store, start, next, end in
            let span = PlanItem(title: S.title, planned: start, due: end, project: S.first)
            let dated = PlanItem(title: S.hall, planned: end, project: S.first)
            let undated = PlanItem(title: S.hall, project: S.first)
            for row in [span, dated, undated] { try store.save(row, replacing: nil) }
            @MainActor
            func ids(focus: Date, zoom: GanttZoom) throws -> Set<UUID> {
                let context = Context(filter: .init(focus: focus), zoom: zoom, selection: .init())
                let input = Scope.Input(store: store, omniEnabled: true, hidden: "", now: start, gantt: context)
                let chart = try input.preview(S.project).impact.chart
                return try Set(#require(chart).groups.flatMap(\.entries).map(\.id))
            }
            #expect(try ids(focus: start, zoom: .day) == [span.id, undated.id])
            for zoom in GanttZoom.allCases {
                #expect(try ids(focus: next, zoom: zoom) == [span.id, dated.id, undated.id])
            }
        }
    }

    @Test("无效项目选择和显示设置需拒绝，时段、缩放、折叠或筛选变化后旧预览不可提交")
    func stale() throws {
        try isolated { store, start, next, _ in
            let filter = PlanFilter(focus: start)
            let context = Context(filter: filter, zoom: .day, selection: .init())
            let input = Scope.Input(store: store, omniEnabled: true, hidden: "", now: start, gantt: context)
            let p = try input.preview(S.project)
            let changed: [Context?] = [
                nil, .init(filter: .init(focus: next), zoom: .day, selection: .init()),
                .init(filter: filter, zoom: .week, selection: .init()),
                .init(filter: filter, zoom: .day, selection: .init(folded: [S.first.id])),
                .init(filter: .init(focus: start, source: .local), zoom: .day, selection: .init())
            ]
            for page in changed {
                #expect(!input.isCurrent(store: store, omniEnabled: true, hidden: "", gantt: page))
                #expect(throws: Problem.self) {
                    try input.apply(p, to: store, omniEnabled: true, hidden: "", now: start, gantt: page)
                }
            }
            let bad = Context(filter: filter, zoom: .day, selection: .init(projects: [S.invalid]))
            for (selected, text) in [(context, S.invalid), (bad, "")] {
                let invalid = Scope.Input(store: store, omniEnabled: true, hidden: text, now: start, gantt: selected)
                #expect(throws: Problem.self) { try invalid.preview(S.project) }
            }
            #expect(store.generation == input.version && !store.preferences.workScope.active)
        }
    }
}
