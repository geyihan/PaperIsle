import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

struct TaskBoardViewTests {
    private enum Fixture {
        static let completed = "复核本周记录", active = "今日学习", note = "保留未保存输入"
    }

    @Test func emptyStateSeparatesFiltersHiddenCompletedAndNoTasks() {
        #expect(TaskBoardUI.emptyState(query: "搜索词", hasFilter: false, showDone: true,
                                       displayedEmpty: true, onlyFinished: false, doneCount: 0)
                == .filtered(hasQuery: true, hasFilter: false))
        #expect(TaskBoardUI.emptyState(query: "", hasFilter: true, showDone: true,
                                       displayedEmpty: true, onlyFinished: false, doneCount: 0)
                == .filtered(hasQuery: false, hasFilter: true))
        #expect(TaskBoardUI.emptyState(query: "", hasFilter: false, showDone: false,
                                       displayedEmpty: false, onlyFinished: true, doneCount: 3)
                == .onlyFinishedHidden(3))
        #expect(TaskBoardUI.emptyState(query: "", hasFilter: false, showDone: true,
                                       displayedEmpty: true, onlyFinished: false, doneCount: 0)
                == .empty)
    }

    @MainActor @Test("仅新快照收起不可见任务的详情，不丢弃草稿")
    func inspectorFollowsFilter() async throws {
        try await WorkspaceTestStartup.run(prepare: { files in
            try LocalState(examples: false).save(to: files.settings)
        }) { model, _ in
            let now = ActionFixture.now
            let parent = PlanItem(title: Fixture.active)
            let item = PlanItem(title: Fixture.completed, status: .done, completed: now, localParentID: parent.id)
            let store = model.plans
            try store.save(parent, replacing: nil)
            try store.save(item, replacing: nil)
            let inspector = PlanTaskInspectorState()
            inspector.open(item, model: model)
            let draft = try #require(inspector.draft)
            let scope = try TaskBoardScope(items: store.items, catalog: nil, version: store.generation,
                                           enabled: false, now: now)
            let input = TaskBoardView.Input(version: store.generation, enabled: false, filter: .init(),
                                            rules: .init(), zone: .current, clock: now)
            let snapshot = try TaskBoardArchive(home: store.reportHome).read()
            func page(_ period: TaskBoardPeriod) throws -> TaskBoardView.Page {
                let request = TaskBoardView.Request(input: input, query: "", reload: UUID(), period: period)
                let result = try TaskBoardProjection(scope: scope, state: snapshot.state, period: period)
                return .init(request: request, scope: scope, snapshot: snapshot, projection: result)
            }
            let visible = try page(.init(focus: now))
            let filtered = try page(.init(focus: now, subset: .doing))
            #expect(!visible.hidesSelection(inspector, current: visible.request, showDone: true))
            #expect(visible.hidesSelection(inspector, current: visible.request, showDone: false))
            #expect(!filtered.hidesSelection(inspector, current: visible.request, showDone: true))
            #expect(filtered.hidesSelection(inspector, current: filtered.request, showDone: true))
            var folds = TaskBoardFolds()
            folds.toggle(parent.id, in: .queue)
            #expect(!visible.hidesSelection(inspector, current: visible.request, showDone: true, folds: folds))
            folds.toggle(parent.id, in: nil)
            #expect(visible.hidesSelection(inspector, current: visible.request, showDone: true, folds: folds))
            draft.form.item.note = Fixture.note
            #expect(!visible.hidesSelection(inspector, current: visible.request, showDone: true, folds: folds))
            #expect(inspector.dirty && !filtered.hidesSelection(inspector, current: filtered.request, showDone: true))
            #expect(inspector.draft === draft && draft.form.item.note == Fixture.note)
        }
    }

    @MainActor @Test("从进行中筛选移出任务后仍能看到并撤销，筛选和排期互不影响")
    func movingFromFilteredLane() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home), now = ActionFixture.now
        let task = PlanItem(title: Fixture.active, status: .doing, planned: now)
        try store.save(task, replacing: nil)
        let version = store.generation, original = store.items
        let saved = try #require(original.first)
        #expect(saved.id == task.id && saved.planned == PlanPolicy.calendar.startOfDay(for: now))
        #expect(saved.original == saved.planned)
        let scope = try TaskBoardScope(items: store.items, catalog: nil, version: version, enabled: false, now: now)
        let archive = TaskBoardArchive(home: home), before = try archive.read()
        var period = TaskBoardPeriod(unit: .week, focus: now, subset: .doing)
        period.revealMove(to: .doing)
        #expect(period.subset == .doing)
        let board = try TaskBoardProjection(scope: scope, state: before.state, period: period)
        let moved = try board.moving(task.id, to: .review, before: nil)
        let after = try archive.save(moved, replacing: before, store: store, version: version)
        let undo = TaskBoardUndo(instance: task.id, version: version, enabled: false, before: before.state, after: after.state)
        period.revealMove(to: .review)
        #expect(period == TaskBoardPeriod(unit: .week, focus: now))
        let next = try TaskBoardProjection(scope: scope, state: after.state, period: period)
        #expect(next.displayed.contains(task.id) && next.location[task.id] == .review)
        let restored = try undo.restoring(after.state, scope: scope, projection: next)
        #expect(restored.columns == before.state.columns)
        _ = try archive.save(restored, replacing: after, store: store, version: version)
        #expect(store.generation == version && store.items == original)
        #expect(PlanStore(home: home).items == original)
    }

    @Test("最小和默认窗口都能完整显示四个工作列和已完成列")
    func completedColumnFits() {
        typealias UI = TaskBoardUI
        let gap = MistLayout.interval
        let lanes = CGFloat(TaskBoardLane.allCases.count)
        let viewport = PlannerLayout.base.width - gap - gap
        let width = UI.columnWidth(viewport: viewport, showDone: UI.showDoneByDefault)
        #expect(UI.showDoneByDefault)
        #expect(width * (lanes + CGFloat(UI.single)) + gap * lanes <= viewport)
        #expect(UI.columnWidth(viewport: viewport, showDone: false) > width)
        let minimum = PlannerLayout.min.width - gap - gap
        #expect(UI.columnWidth(viewport: minimum, showDone: true) == UI.minWidth)
        #expect(UI.minWidth * (lanes + CGFloat(UI.single)) + gap * lanes <= minimum)
    }

    @Test("没有匹配任务与仅剩已完成任务可以区分，完成项不进入在制列")
    func completedMatches() throws {
        let today = PlanPolicy.calendar.startOfDay(for: .now)
        let finished = PlanItem(title: "复习笔记", status: .done, completed: today)
        let active = PlanItem(title: "整理项目")
        let cancelled = PlanItem(title: finished.title, status: .cancelled)
        let scope = try TaskBoardScope(items: [finished, active, cancelled], catalog: nil, version: UUID(),
                                       enabled: false, now: today)
        let mixed = try TaskBoardProjection(scope: scope, state: .init())
        #expect(!mixed.onlyFinished && mixed.done == [finished.id])
        #expect(mixed.lanes.flatMap(\.all) == [active.id])
        let result = try TaskBoardProjection(scope: scope, state: .init(), query: finished.title)
        #expect(result.onlyFinished && result.displayed == [finished.id])
        #expect(result.lanes.allSatisfy { $0.shown.isEmpty })
        let none = try TaskBoardProjection(scope: scope, state: .init(), query: "无匹配")
        #expect(!none.onlyFinished && none.displayed.isEmpty)
    }

    @Test func refreshPreservesOnlyAnIdenticalVisibleScope() {
        let version = UUID()
        func request(_ version: UUID, enabled: Bool = true, filter: PlanFilter = .init(),
                     query: String = "", rules: ActionRules = .init()) -> TaskBoardView.Request {
            let input = TaskBoardView.Input(version:version,enabled:enabled,filter:filter,
                                            rules:rules,zone:.current,clock:Date())
            return .init(input:input,query:query,reload:UUID())
        }
        let initial = request(version)
        #expect(initial.keepsLayout(for:request(version)))
        var changed = initial
        changed.period.subset = .done
        #expect(!initial.keepsLayout(for: changed))
        changed.period = .init(unit: .week, focus: initial.period.focus)
        #expect(!initial.keepsLayout(for: changed))
        changed.period = .init(focus: initial.period.interval.end)
        #expect(!initial.keepsLayout(for: changed))
        #expect(!initial.keepsLayout(for:request(UUID())))
        #expect(!initial.keepsLayout(for:request(version,enabled:false)))
        #expect(!initial.keepsLayout(for:request(version,filter:.init(source:.local))))
        #expect(!initial.keepsLayout(for:request(version,query:"另一项")))
        var rules = ActionRules()
        rules.waitingTag = "new"
        #expect(!initial.keepsLayout(for:request(version,rules:rules)))
    }

    @Test("跟随今天跨午夜或唤醒，浏览历史日期时保持焦点和筛选")
    func rollover() throws {
        let today = TaskBoardPeriod()
        #expect(today.unit == .day && today.contains(Date()))
        let prior = try WeekPolicy.decode("2020-12-28")
        let cursor = TaskBoardPeriod(focus: prior, subset: .doing)
        let next = cursor.interval.end
        let moved = cursor.refreshed(from: prior, zone: .current, to: next, zone: .current)
        #expect(moved.focus == next && moved.subset == .doing)
        let later = try #require(WeekPolicy.shift(prior, by: WeekPolicy.next))
        #expect(cursor.refreshed(from: next, zone: .current, to: later, zone: .current) == cursor)
        let month = TaskBoardPeriod(unit: .month, focus: prior)
        let nextMonth = month.refreshed(from: prior, zone: .current, to: later, zone: .current)
        #expect(nextMonth.unit == .month && nextMonth.contains(later) && !nextMonth.contains(prior))
    }

    @MainActor @Test func layoutDoesNotWritePlanOrPreferences() async throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let model = Workspace(files: WorkspaceFiles(home:home))
        let store = model.plans
        let task = PlanItem(title:String(repeating:"标题", count:80))
        try store.save(task, replacing:nil)
        let version = store.generation
        for scheme in [ColorScheme.light,.dark] {
            let board = TaskBoardView(model:model,store:store,filter:.init(),clearSelection:{},edit:{ _ in })
            let host = NSHostingView(rootView:board.environment(\.colorScheme,scheme))
            host.setFrameSize(.init(width:620,height:410))
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width <= 620)
            let editor = TaskBoardSettings(state:.init()) { _ in Issue.record("未确认时不可保存") }
            let form = NSHostingView(rootView:editor.environment(\.colorScheme,scheme))
            form.layoutSubtreeIfNeeded()
            #expect(form.fittingSize.width == TaskBoardUI.settingsWidth)
        }
        #expect(store.generation == version)
        #expect(store.items == [task])
        #expect(!FileManager.default.fileExists(atPath:home.appending(path:TaskBoardPolicy.file).path))
    }
}
