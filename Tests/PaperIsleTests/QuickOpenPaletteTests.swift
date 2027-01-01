import AppKit
import Foundation
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("快速打开知识与计划", .serialized)
struct QuickOpenPaletteTests {
    private enum Sample {
        static let title = "整理访谈", project = "研究", duplicate = "其他项目"
        static let library = "样本库", note = "整理访谈方法", body = "仅正文可见", draft = "只在备注中"
        static let tag = "备忘", view = "今日访谈", outside = "范围外", remote = "remote"
        static let previous = "old", task = "task", denied = "denied", domain = "missing"
        static let empty = "", tagQuery = "#备忘", folderQuery = "样本库/整理"
        static let timeout = Duration.seconds(10), step = Duration.milliseconds(10)
    }

    private func page(_ text: String, _ group: QuickOpenGroup, _ plans: QuickOpenPlans,
                      shelves: [Shelf] = [], project: PlanFacet? = nil) throws -> QuickOpenPalette {
        try QuickOpenPalette.run(text, group: group, project: project, shelves: shelves, state: LocalState(), plans: plans)
    }

    @Test("任务精确命中优先，空查询、文库路径和标签保持原有语义，不搜索备注或正文")
    func mixed() throws {
        let article = Document(title: Sample.note, body: Sample.body, tags: [Sample.tag])
        let library = Library(id: UUID(), name: Sample.library, revision: UUID(),
                              root: FileManager.default.temporaryDirectory.appending(path: Sample.library), documents: [article])
        let shelves = [Shelf(library: library, mode: .readOnly)]
        let task = PlanItem(title: Sample.title, note: Sample.draft)
        let source = QuickOpenPlans(version: UUID(), items: [task], work: .init(), catalog: nil, views: [], permit: nil)
        let palette = try page(Sample.title, .all, source, shelves: shelves)
        let entry = QuickOpenPalette.Target.entry(.document(.init(library: library.id, document: article.id)))
        #expect(palette.rows.map(\.id) == [.task(task.id, task.reviewIdentity), entry])
        #expect(try page(Sample.title, .library, source, shelves: shelves).rows.map(\.id) == [entry])
        for phrase in [Sample.draft, Sample.body] {
            #expect(try page(phrase, .all, source, shelves: shelves).rows.isEmpty)
        }
        for phrase in [Sample.tagQuery, Sample.folderQuery] {
            #expect(try page(phrase, .all, source, shelves: shelves).rows.map(\.id) == [entry])
        }
        #expect(try page(Sample.empty, .all, source, shelves: shelves).rows.map(\.id)
                == [entry, .entry(.library(library.id))])
        #expect(try page(Sample.empty, .commands, source).rows.count == QuickOpenCommand.allCases.count)
        #expect(try page(PlannerLayout.morning, .commands, source).rows.map(\.id) == [.command(.morning)])
    }

    @Test("同名项目仅按标识下钻，历史期次、丢失副本、取消项及范围外任务不可选")
    func visibility() throws {
        let local = try PlanFacet.local(ActionFixture.facet.name)
        let outside = try PlanFacet.local(Sample.outside)
        let visible = PlanItem(title: Sample.title, project: local)
        let remote = ActionFixture.item(Sample.remote)
        let previous = ActionFixture.item(Sample.previous)
        let missing = PlanItem(title: Sample.denied, origin: .omniFocus, remoteID: Sample.denied, missing: true)
        let cancelled = PlanItem(title: Sample.title, status: .cancelled, project: local)
        let denied = PlanItem(title: Sample.title, project: outside)
        var catalog = ActionFixture.catalog([remote, previous])
        catalog.completionStates?[Sample.previous] = .init(repeating: true, past: true, modified: nil)
        let tasks = [visible, denied, cancelled, remote, previous, missing]
        let view = PlannerSmartView(name: Sample.view, target: .taskBoard, source: .omniFocus)
        let work = PlanWorkScope(excludedProjects: [outside.id])
        let enabled = QuickOpenPlans(version: UUID(), items: tasks, work: work, catalog: catalog, views: [view], permit: UUID())
        let disabled = QuickOpenPlans(version: UUID(), items: tasks, work: work, catalog: catalog, views: [view], permit: nil)
        let localID = QuickOpenPalette.Target.task(visible.id, visible.reviewIdentity)
        #expect(try page(Sample.empty, .tasks, enabled).rows.map(\.id) == [localID, .task(remote.id, remote.reviewIdentity)])
        #expect(try page(Sample.empty, .tasks, enabled, project: local).rows.map(\.id) == [localID])
        #expect(try page(Sample.empty, .tasks, disabled).rows.map(\.id) == [localID])
        #expect(try page(Sample.empty, .views, disabled).rows.isEmpty)
        #expect(try page(Sample.empty, .views, enabled).rows.map(\.id) == [.view(view)])
        let projects = try page(Sample.empty, .projects, enabled)
        #expect(projects.rows.contains(where: { $0.id == .project(ActionFixture.facet, remote: true) }))
        #expect(try page(Sample.empty, .projects, disabled).rows.map(\.id) == [.project(local, remote: false)])
        let locked = QuickOpenPlans(version: UUID(), items: tasks, work: .init(includedFolders: [Sample.domain]),
                                    catalog: nil, views: [], permit: nil)
        #expect(throws: Problem.self) { _ = try page(Sample.empty, .tasks, locked) }
        #expect(try page(Sample.title, .all, locked).rows.isEmpty)
    }

    @Test("只保留前一页，取消后不能继续交付计划结果")
    func bounded() async throws {
        let tasks = (0...QuickOpenPolicy.rowLimit).map { _ in PlanItem(title: Sample.title) }
        let source = QuickOpenPlans(version: UUID(), items: tasks, work: .init(), catalog: nil, views: [], permit: nil)
        let results = try page(Sample.title, .tasks, source)
        #expect(results.total == tasks.count)
        #expect(results.rows.count == QuickOpenPolicy.rowLimit)
        #expect(Set(results.rows.compactMap(\.disambiguation)).count == QuickOpenPolicy.rowLimit)
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try QuickOpenPalette.run(Sample.title, group: .tasks, shelves: [], state: .init(), plans: source)
        }
        await #expect(throws: CancellationError.self) { try await job.value }
    }

    @Test("项目改名保留原标识时按最新目录展示，下钻保留全部关联本机任务")
    func renamedProject() throws {
        let old = PlanFacet(id: ActionFixture.facet.id, path: [Sample.previous])
        let first = PlanItem(title: Sample.title, project: old)
        let second = PlanItem(title: Sample.note, project: ActionFixture.facet)
        let source = QuickOpenPlans(version: UUID(), items: [first, second], work: .init(),
                                    catalog: ActionFixture.catalog([]), views: [], permit: UUID())
        let list = try page(ActionFixture.facet.name, .projects, source)
        #expect(list.rows.contains { $0.id == .project(ActionFixture.facet, remote: false) })
        let scoped = try page(Sample.empty, .tasks, source, project: ActionFixture.facet)
        #expect(scoped.rows.map(\.name) == [Sample.title, Sample.note])
        #expect(scoped.rows.allSatisfy { $0.location.contains(ActionFixture.facet.name) })
    }

    @MainActor
    @Test("导航在窗口挂载前撤销，释放自动刷新，不把待办命令带到下一次打开")
    func abandonedCommand() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let source = try #require(try QuickOpenInput(store: model.plans, model: model).resolved(in: .commands))
            let commands = try page(Sample.empty, .commands, source)
            model.panel = .quickOpen
            _ = try model.openQuickPlan(.command(.morning), page: commands)
            #expect(model.planner.blocked(panel: model.panel, inProgress: false))
            #expect(model.planner.quickRequest != nil)
            model.panel = nil
            #expect(model.planner.quickRequest == nil)
            #expect(!model.planner.blocked(panel: model.panel, inProgress: false))
            #expect(PlanCenter(model: model).restoresPageState)
            model.panel = .quickOpen
            _ = try model.openQuickPlan(.command(.board), page: commands)
            #expect(model.panel == nil && model.plannerHomeSection == .taskBoard)
            #expect(model.closePlannerHome())
        }
    }

    @MainActor
    @Test("冷搜索只读取已校验的存档，在选择时重新核对版本")
    func coldOpen() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let writer = PlanStore(home: model.files.home)
            let task = PlanItem(title: Sample.title)
            try writer.save(task, replacing: nil)
            let input = QuickOpenInput(store: nil, model: model)
            let first = try #require(try input.resolved(in: .tasks))
            let cached = QuickOpenInput(store: nil, model: model, cached: first.snapshot)
            #expect(try cached.resolved(in: .tasks)?.version == first.version)
            let stalePage = try page(Sample.title, .all, first)
            let target = try #require(stalePage.rows.first?.id)
            try writer.save(PlanItem(title: Sample.duplicate), replacing: nil)
            let updated = try #require(try cached.resolved(in: .tasks))
            #expect(updated.version != first.version && updated.items == writer.items)
            model.panel = .quickOpen
            #expect(throws: Problem.self) { _ = try model.openQuickPlan(target, page: stalePage) }
            #expect(model.panel?.id == Panel.quickOpen.id)
            let live = try page(Sample.title, .all, updated)
            #expect(try model.openQuickPlan(target, page: live) == nil)
            #expect(model.planner.inspectionID == task.id)
        }
    }

    @MainActor
    @Test("只检查原任务，不生成重复任务，输入保护、并发写入和异机版本变化时保留快速打开")
    func inspectAndStale() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let store = model.plans
            let first = PlanItem(title: Sample.title, project: try .local(Sample.project))
            try store.save(first, replacing: nil)
            let plans = try #require(try QuickOpenInput(store: store, model: model).resolved(in: .tasks))
            let results = try page(Sample.empty, .tasks, plans)
            let target = try #require(results.rows.first?.id)
            let projects = try page(Sample.empty, .projects, plans)
            let project = try #require(projects.rows.first?.id)
            model.panel = .quickOpen
            #expect(try model.openQuickPlan(project, page: projects) == first.project)
            #expect(model.panel?.id == Panel.quickOpen.id)
            model.planner.homeDraft = true
            #expect(throws: Problem.self) { _ = try model.openQuickPlan(target, page: results) }
            model.planner.homeDraft = false
            try await model.planner.planWrites.run {
                #expect(throws: Problem.self) { _ = try model.openQuickPlan(target, page: results) }
                #expect(model.panel?.id == Panel.quickOpen.id)
            }
            #expect(try model.openQuickPlan(target, page: results) == nil)
            guard case let .planner(seed, _) = model.panel else { Issue.record("未进入任务详情"); return }
            #expect(seed == first && model.planner.inspectionID == first.id)
            #expect(store.items == [first])
            model.panel = .quickOpen
            let other = PlanStore(home: model.files.home)
            try other.save(PlanItem(title: Sample.duplicate), replacing: nil)
            let stale = QuickOpenInput(store: store, model: model)
            #expect(try stale.resolved(in: .all) == nil)
            #expect(throws: Problem.self) { _ = try stale.resolved(in: .tasks) }
            #expect(throws: Problem.self) { _ = try model.openQuickPlan(target, page: results) }
            #expect(model.panel?.id == Panel.quickOpen.id)
        }
    }

    @MainActor
    @Test("智能视图须重验，未变更时只消费一次快捷导航并打开已保存的看板")
    func smartViewNavigation() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let view = PlannerSmartView(name: Sample.view, target: .taskBoard, dateRule: .currentWeek, source: .local)
            let archive = PlannerSmartViewStore(home: model.files.home)
            try archive.save([view])
            let plans = try #require(try QuickOpenInput(store: model.plans, model: model).resolved(in: .views))
            let results = try page(Sample.empty, .views, plans)
            let target = try #require(results.rows.first?.id)
            model.panel = .quickOpen
            try archive.save([])
            #expect(throws: Problem.self) { _ = try model.openQuickPlan(target, page: results) }
            #expect(model.panel?.id == Panel.quickOpen.id)
            try archive.save([view])
            _ = try model.openQuickPlan(target, page: results)
            try #require(model.planner.quickRequest != nil)
            let token = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: token))
            defer { defaults.removePersistentDomain(forName: token) }
            defaults.set(false, forKey: CalendarBusyFeed.preference)
            let planner = PlanCenter(model: model)
            #expect(!planner.restoresPageState)
            let host = NSHostingView(rootView: planner.environmentObject(model).defaultAppStorage(defaults))
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: PlannerLayout.size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            let deadline = ContinuousClock.now.advanced(by: Sample.timeout)
            while !(await model.plans.derivedCache.consumers.contains(.taskBoard)) {
                try #require(ContinuousClock.now < deadline)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: Sample.step)
            }
            #expect(model.planner.quickRequest == nil)
            #expect(model.plans.items.isEmpty)
        }
    }
}
