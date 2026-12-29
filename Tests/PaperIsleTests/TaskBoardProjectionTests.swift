import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct TaskBoardProjectionTests {
    typealias F = ActionFixture
    private enum Shift {
        static let day = PlanPolicy.calendar.startOfDay(for: F.now)
        static let start = PlanClock(hour: 11, minute: .zero)
        static let next = PlanClock(hour: 16, minute: .zero)
        static let minutes = 90
        static let shortWork: TimeInterval = 35
        static let margin: TimeInterval = 1
        static let group = "系统学习", lesson = "章节练习", remote = "reading", nested = "correction"
    }

    @Test("已有用时的任务变为上级时，保留当期投入，父子不重复计卡或计时")
    func parentWork() throws {
        let start = try #require(Shift.start.exactDate(on: Shift.day))
        let middle = start.addingTimeInterval(Shift.shortWork)
        let end = middle.addingTimeInterval(Shift.shortWork)
        let seconds = Int(Shift.shortWork)
        var parent = PlanItem(title: Shift.group)
        try parent.recordWork(.init(kind: .manual, spans: [.init(start: start, end: middle)]))
        var child = PlanItem(title: Shift.lesson, localParentID: parent.id)
        try child.recordWork(.init(kind: .manual, spans: [.init(start: middle, end: end)]))
        let focus = TaskBoardPeriod(focus: Shift.day)
        func board(_ rows: [PlanItem], query: String = "", source: PlanOrigin? = nil) throws -> TaskBoardProjection {
            let scope = try TaskBoardScope(items: rows, catalog: nil, version: UUID(), enabled: false,
                                           filter: .init(source: source), now: end)
            return try TaskBoardProjection(scope: scope, state: .init(), query: query, period: focus)
        }
        #expect(try board([parent]).summary.actualSeconds == seconds)
        let result = try board([child, parent])
        #expect(result.summary.total == 1 && result.displayed == [child.id])
        #expect(result.location[parent.id] == nil && result.summary.actualSeconds == seconds + seconds)
        #expect(result.metrics[child.id]?.actualSeconds == seconds)
        #expect(try board([parent, child], query: Shift.lesson).summary.actualSeconds == seconds)
        #expect(try board([parent, child], query: Shift.group).summary.actualSeconds == seconds + seconds)
        #expect(try board([parent, child], source: .markdown).summary.actualSeconds == .zero)
    }

    @Test("外部父任务不占用列，关闭扩展或排除项目后汇总不泄露其用时")
    func remoteGroupVisibility() throws {
        var parent = F.item(Shift.remote)
        let end = Shift.day.addingTimeInterval(Shift.shortWork)
        try parent.recordWork(.init(kind: .manual, spans: [.init(start: Shift.day, end: end)]))
        let rows = [parent, F.item(Shift.nested)]
        let catalog = F.catalog(rows, parents: [Shift.nested: Shift.remote])
        func total(_ enabled: Bool, preferences: PlanPreferences = .init()) throws -> Int {
            let scope = try TaskBoardScope(items: rows, catalog: catalog, version: UUID(), enabled: enabled,
                                           preferences: preferences, now: end, includeCompletedHistory: true)
            let board = try TaskBoardProjection(scope: scope, state: .init(), period: .init(focus: end))
            #expect(board.location[parent.id] == nil && board.displayed.isEmpty)
            return board.summary.actualSeconds
        }
        var prefs = PlanPreferences()
        prefs.workScope.excludedProjects = [F.facet.id]
        #expect(try total(true) == Int(Shift.shortWork))
        #expect(try total(false) == .zero)
        #expect(try total(true, preferences: prefs) == .zero)
    }

    @Test("OmniFocus 计划从精确开始时刻标记当前时段，结束后不自动结算")
    func remoteExecutionInterval() throws {
        let start = try #require(Shift.start.exactDate(on: Shift.day))
        let end = start.addingTimeInterval(TimeInterval(Shift.minutes * PlanWorkPolicy.secondsPerMinute))
        var remote = F.item("scheduled")
        remote.planned = Shift.day
        remote.remotePlan = Shift.day
        let key = try #require(remote.remoteID)
        var catalog = F.catalog([remote])
        catalog.plannedDates = [key: start]
        catalog.taskMeta?[key] = .init(estimatedMinutes: Shift.minutes)
        let version = UUID()
        func scope(_ now: Date) throws -> TaskBoardScope {
            try TaskBoardScope(items: [remote], catalog: catalog, version: version, enabled: true, now: now)
        }
        let before = try scope(start.addingTimeInterval(-Shift.margin))
        #expect(before.nextChange == start)
        #expect(before.cards[remote.id]?.phase == .upcoming)
        #expect(try TaskBoardProjection(scope: before, state: .init()).location[remote.id] == .queue)
        let active = try scope(start)
        #expect(active.nextChange == end)
        #expect(active.cards[remote.id]?.item == remote)
        let row = try #require(active.cards[remote.id])
        let cursor = TaskBoardPeriod(focus: start)
        let detail = TaskBoardCardDetail(row, metrics: cursor.metrics(for: row, now: start), period: cursor)
        #expect(detail.schedule?.contains(Shift.start.label) == true)
        #expect(detail.time?.contains(PlanTimeModel.formatMinutes(Shift.minutes)) == true)
        #expect(row.phase == .current && row.execution == .todo)
        #expect(try TaskBoardProjection(scope: active, state: .init()).location[remote.id] == .queue)
        let after = try scope(end)
        #expect(after.cards[remote.id]?.phase == .missed)
        #expect(try TaskBoardProjection(scope: after, state: .init()).location[remote.id] == .queue)
        #expect(after.cards[remote.id]?.item.actualSeconds == .zero)
        let off = try TaskBoardScope(items: [remote], catalog: catalog, version: version, enabled: false, now: start)
        #expect(off.cards.isEmpty && off.nextChange == nil)
    }

    @Test("分段间隔保持待处理，自动排序随状态切换，手动移动优先")
    func segmentsAndManualPositions() throws {
        let parts = [Shift.start, Shift.next].map {
            PlanSchedulePart(day: Shift.day, clock: $0, minutes: Shift.minutes)
        }
        var task = PlanItem(title: "阅读练习")
        try task.setScheduleParts(parts)
        let unspecific = PlanItem(title: "仅日期", planned: Shift.day)
        let first = try parts[0].interval(), second = try parts[1].interval()
        let version = UUID()
        func projection(at now: Date, state: TaskBoardState) throws -> TaskBoardProjection {
            let scope = try TaskBoardScope(items: [task, unspecific], catalog: nil, version: version,
                                           enabled: false, now: now)
            return try TaskBoardProjection(scope: scope, state: state)
        }
        var sorted = TaskBoardState()
        sorted.columns[0].positions = [task.id]
        sorted.columns[0].followsStatus = [task.id]
        let active = try projection(at: first.start, state: sorted)
        #expect(active.location[task.id] == .queue && active.location[unspecific.id] == .queue)
        #expect(try projection(at: first.end, state: sorted).location[task.id] == .queue)
        #expect(try projection(at: second.start, state: sorted).location[task.id] == .queue)
        task.status = .doing
        #expect(try projection(at: second.start, state: sorted).location[task.id] == .doing)
        let started = try projection(at: second.start, state: sorted)
        let pinned = try started.moving(task.id, to: .queue, before: nil)
        #expect(try projection(at: second.start, state: pinned).location[task.id] == .queue)
        let review = try started.moving(task.id, to: .review, before: nil)
        #expect(try projection(at: second.start, state: review).location[task.id] == .review)
    }

    @Test("未满一分钟的投入可识别，等待标签和已完成优先")
    func actualEffortAndWaiting() throws {
        let span = PlanWorkSpan(start: F.now.addingTimeInterval(-Shift.shortWork), end: F.now)
        var logged = PlanItem(title: "短练习")
        try logged.recordWork(.init(kind: .focus, spans: [span]))
        var waiting = F.item("awaiting")
        waiting.tags = [F.wait]
        waiting.actualMinutes = Shift.minutes
        var rules = ActionRules()
        rules.waitingTag = F.wait.id
        let done = PlanItem(title: "已交付", status: .done, completed: F.now, actualMinutes: Shift.minutes)
        let scope = try TaskBoardScope(items: [logged, waiting, done], catalog: F.catalog([waiting]),
                                       version: UUID(), enabled: true, rules: rules, now: F.now)
        let board = try TaskBoardProjection(scope: scope, state: .init())
        #expect(board.location[logged.id] == .doing)
        #expect(board.location[waiting.id] == .waiting)
        #expect(board.done == [done.id] && board.location[done.id] == nil)
    }

    @Test func hiddenWorkStillOccupiesCapacity() throws {
        let local = PlanItem(title:"显示")
        let source = PlanItem(title:"显示二", status:.doing)
        let hidden = F.item("hidden")
        var state = TaskBoardState()
        state.columns[1].limit = 2
        state.columns[1].positions = [hidden.id]
        let scope = try TaskBoardScope(items:[local,hidden,source], catalog:F.catalog([hidden]),
            version:UUID(), enabled:true, filter:.init(source:.local), now:F.now)
        let board = try TaskBoardProjection(scope:scope, state:state, query:"显示")
        #expect(board.lanes[1].full)
        #expect(board.lanes[1].shown == [source.id])
        #expect(board.lanes[1].all == [hidden.id,source.id])
        #expect(throws: Problem.self) { try board.destination(for:local.id,lane:.doing) }
        #expect(throws: Problem.self) { try board.destination(for:hidden.id,lane:.queue) }
        #expect(try board.destination(for:source.id,lane:.doing).full)
        #expect(try board.destination(for:source.id,lane:.queue).id == .queue)
        let filtered = try TaskBoardProjection(scope:scope, state:state, query:"显示二")
        #expect(filtered.displayed == [source.id])
        #expect(filtered.lanes[1].all == board.lanes[1].all)
        var prefs = PlanPreferences()
        prefs.workScope.excludedProjects = [F.facet.id]
        let limited = try TaskBoardScope(items:[local,hidden,source], catalog:F.catalog([hidden]),
            version:UUID(), enabled:true, preferences:prefs, now:F.now)
        let subset = try TaskBoardProjection(scope:limited,state:state)
        #expect(!subset.lanes[1].full)
        #expect(subset.location[hidden.id] == nil)
    }

    @Test func completionAndRepetition() throws {
        let finished = PlanItem(title:"已完成", status:.done, completed:F.now)
        var row = F.item("again")
        row.reviewID = UUID()
        var state = TaskBoardState()
        state.columns[1].limit = 1
        state.columns[1].positions = [row.id,finished.id]
        let scope = try TaskBoardScope(items:[row,finished],catalog:F.catalog([row]),version:UUID(),enabled:true,now:F.now)
        let board = try TaskBoardProjection(scope:scope,state:state)
        #expect(board.done == [finished.id])
        #expect(board.location[row.reviewIdentity] == .queue)
        #expect(board.lanes[1].all.isEmpty)
        #expect(throws: Problem.self) { try board.destination(for:finished.id,lane:.doing) }
        #expect(throws: Problem.self) { try TaskBoardProjection(scope:scope,state:state,query:"越界\n") }
    }

    @Test func priorityAndGrouping() throws {
        let root = PlanItem(title:"Alpha")
        var leaf = PlanItem(title:"child")
        leaf.localParentID = root.id
        var waiting = F.item("external")
        waiting.tags = [F.wait]
        var rules = ActionRules()
        rules.waitingTag = F.wait.id
        let scope = try TaskBoardScope(items:[waiting,root,leaf],catalog:F.catalog([waiting]),
            version:UUID(),enabled:true,rules:rules,now:F.now)
        let original = try TaskBoardProjection(scope:scope,state:.init(),query:"alpha")
        #expect(original.displayed == [leaf.id])
        #expect(original.location[waiting.id] == .waiting)
        var state = TaskBoardState()
        state.columns[0].positions = [leaf.id,waiting.id]
        let changed = try TaskBoardProjection(scope:scope,state:state)
        #expect(changed.lanes[0].shown == [leaf.id,waiting.id])
        #expect(changed.location[waiting.id] == .queue)
    }
}

extension TaskBoardProjectionTests {
    private enum Branch {
        static let group = "课程", module = "导论", next = "练习甲", later = "练习乙", other = "练习丙"
        static let hidden = "讲义", phrase = "练习", completed = "阅读", active = "备课"
    }

    @Test("搜索祖先时保留整条路径，收起、定位和切换列不改变任务数量")
    func parentSearchAndFolding() throws {
        let root = PlanItem(title: Branch.group)
        let module = PlanItem(title: Branch.module, localParentID: root.id)
        let active = PlanItem(title: Branch.active, status: .doing, planned: Shift.day, localParentID: module.id)
        let next = PlanItem(title: Branch.next, planned: Shift.day, localParentID: module.id)
        let finished = PlanItem(title: Branch.completed, status: .done, completed: F.now, localParentID: module.id)
        let other = PlanItem(title: Branch.other, planned: Shift.day)
        let scope = try TaskBoardScope(items: [other, active, finished, module, root, next], catalog: nil,
                                       version: UUID(), enabled: false, now: F.now)
        let period = TaskBoardPeriod(focus: Shift.day)
        let board = try TaskBoardProjection(scope: scope, state: .init(), query: root.title, period: period)
        let queue = try #require(board.lanes.first { $0.id == .queue })
        let doing = try #require(board.lanes.first { $0.id == .doing })
        let expected: Set<UUID> = [active.id, next.id, finished.id]
        #expect(board.displayed == expected && board.summary.total == expected.count)
        #expect(queue.all == [other.id, next.id] && queue.shown == [next.id])
        #expect(board.completedOutline.rows.map(\.id) == [root.id, module.id, finished.id])
        var folds = TaskBoardFolds()
        folds.toggle(module.id, in: .queue)
        folds.toggle(root.id, in: .queue)
        folds.toggle(root.id, in: nil)
        #expect(queue.outline.visible(collapsed: folds.collapsed(in: .queue)).map(\.id) == [root.id])
        #expect(doing.outline.visible(collapsed: folds.collapsed(in: .doing)).map(\.id) == [root.id, module.id, active.id])
        folds.reveal(next.id, in: .queue, projection: board)
        #expect(folds.collapsed(in: .queue).isEmpty && folds.collapsed(in: nil) == [root.id])
        folds.reveal(finished.id, in: nil, projection: board)
        #expect(folds.collapsed(in: nil).isEmpty)
        folds.toggle(root.id, in: .queue)
        folds.retain([module.id: module.title].keys)
        #expect(folds.collapsed(in: .queue).isEmpty)
        let narrow = try TaskBoardProjection(scope: scope, state: .init(), query: next.title, period: period)
        let result = try #require(narrow.lanes.first { $0.id == .queue })
        #expect(result.outline.rows.map(\.id) == [root.id, module.id, next.id])
        #expect(narrow.displayed == [next.id] && narrow.completedOutline.rows.isEmpty)
    }

    @Test("同名父任务各自成组，重排只交换可见同级位置，跨列仍归原父任务")
    func groupedPositions() throws {
        let root = PlanItem(title: Branch.group), another = PlanItem(title: Branch.group)
        let first = PlanItem(title: Branch.next, localParentID: root.id)
        let second = PlanItem(title: Branch.later, localParentID: root.id)
        let hidden = PlanItem(title: Branch.hidden, localParentID: root.id)
        let other = PlanItem(title: Branch.other, localParentID: another.id)
        let active = PlanItem(title: Branch.active, status: .doing, localParentID: another.id)
        let scope = try TaskBoardScope(items: [first, other, hidden, second, another, root, active],
                                       catalog: nil, version: UUID(), enabled: false, now: F.now)
        let board = try TaskBoardProjection(scope: scope, state: .init(), query: Branch.phrase)
        let queue = try #require(board.lanes.first { $0.id == .queue })
        #expect(queue.outline.rows.map(\.id) == [root.id, first.id, second.id, another.id, other.id])
        #expect(board.siblings(of: second.id, in: queue) == [first.id, second.id])
        #expect(board.ordinal[other.id] == .zero && board.ordinal[second.id] == TaskBoardUI.single)
        #expect(throws: Problem.self) { try board.moving(first.id, to: .queue, before: other.id) }
        #expect(throws: Problem.self) { try board.moving(first.id, to: .queue, before: nil, onGroup: another.id) }
        #expect(try board.moving(first.id, to: .queue, before: nil, onGroup: root.id) == TaskBoardState())
        #expect(throws: Problem.self) { try board.moving(root.id, to: .doing, before: nil) }
        let sorted = try board.moving(first.id, to: .queue, before: nil)
        let restored = try TaskBoardProjection(scope: scope, state: sorted)
        let after = try #require(restored.lanes.first { $0.id == .queue })
        #expect(after.all == [second.id, other.id, hidden.id, first.id])
        #expect(after.outline.rows.map(\.id) == [root.id, second.id, hidden.id, first.id, another.id, other.id])
        let moved = try restored.moving(second.id, to: .doing, before: active.id)
        #expect(try restored.moving(second.id, to: .doing, before: nil, onGroup: another.id) == moved)
        let changed = try TaskBoardProjection(scope: scope, state: moved)
        let doing = try #require(changed.lanes.first { $0.id == .doing })
        #expect(doing.outline.rows.map(\.id) == [another.id, active.id, root.id, second.id])
        #expect(changed.automaticTargets == [second.id: .queue])
        let reset = try changed.restoringAutomatic(second.id)
        let automatic = try TaskBoardProjection(scope: scope, state: reset)
        #expect(automatic.location[second.id] == .queue)
        let original = try #require(automatic.lanes.first { $0.id == .queue })
        #expect(original.outline.ancestors(of: second.id) == [root.id])
    }

    @Test("只显示顶级任务时排序仍保留隐藏父组的位置")
    func hiddenGroupKeepsPosition() throws {
        let parent = PlanItem(title: Branch.group)
        let child = PlanItem(title: Branch.hidden, localParentID: parent.id)
        let first = PlanItem(title: Branch.next), second = PlanItem(title: Branch.later)
        let scope = try TaskBoardScope(items: [first, parent, child, second], catalog: nil,
                                       version: UUID(), enabled: false, now: F.now)
        let filtered = try TaskBoardProjection(scope: scope, state: .init(), query: Branch.phrase)
        let moved = try filtered.moving(second.id, to: .queue, before: first.id)
        let full = try TaskBoardProjection(scope: scope, state: moved)
        let queue = try #require(full.lanes.first { $0.id == .queue })
        #expect(queue.outline.rows.map(\.id) == [second.id, parent.id, child.id, first.id])
    }

    @Test("标签只命中子卡时保留同级边界，不显示上级或允许跨组换位")
    func filteredSiblings() throws {
        let root = PlanItem(title: Branch.group), otherRoot = PlanItem(title: Branch.module)
        let first = PlanItem(title: Branch.next, tags: [F.wait], localParentID: root.id)
        let other = PlanItem(title: Branch.other, tags: [F.wait], localParentID: otherRoot.id)
        let second = PlanItem(title: Branch.later, tags: [F.wait], localParentID: root.id)
        let doing = PlanItem(title: Branch.active, status: .doing, tags: [F.wait], localParentID: otherRoot.id)
        let items = [root, otherRoot, first, other, second, doing]
        let narrow = try TaskBoardScope(items: items, catalog: nil, version: UUID(), enabled: false,
                                        preferences: .init(group: .tag), filter: .init(selected: [F.wait.id]), now: F.now)
        let board = try TaskBoardProjection(scope: narrow, state: .init())
        let queue = try #require(board.lanes.first { $0.id == .queue })
        #expect(queue.outline.rows.map(\.id) == [first.id, other.id, second.id])
        #expect(board.siblings(of: first.id, in: queue) == [first.id, second.id])
        #expect(try TaskBoardProjection(scope: narrow, state: .init(), query: root.title).displayed.isEmpty)
        #expect(throws: Problem.self) { try board.moving(other.id, to: .queue, before: first.id) }
        let all = try TaskBoardScope(items: items, catalog: nil, version: narrow.version, enabled: false, now: F.now)
        let sorted = try board.moving(second.id, to: .queue, before: first.id)
        let restored = try TaskBoardProjection(scope: all, state: sorted)
        #expect(try restored.destination(for: first.id, lane: .queue).all == [second.id, other.id, first.id])
        let moved = try board.moving(first.id, to: .doing, before: doing.id)
        let changed = try TaskBoardProjection(scope: all, state: moved)
        #expect(try changed.destination(for: first.id, lane: .doing).all == [doing.id, first.id])
    }

    @MainActor @Test("等待标签变更后撤销不能将子任务放回已满列")
    func undoAfterWaitingRuleChange() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home), root = PlanItem(title: Branch.group)
        let child = PlanItem(title: Branch.next, localParentID: root.id)
        try store.save(root, replacing: nil)
        try store.save(child, replacing: nil)
        let version = store.generation
        var remote = F.item(Shift.remote)
        remote.tags = [F.wait]
        func scope(_ rules: ActionRules) throws -> TaskBoardScope {
            try TaskBoardScope(items: store.items + [remote], catalog: F.catalog([remote]), version: version,
                               enabled: true, rules: rules, now: F.now)
        }
        let archive = TaskBoardArchive(home: home), start = try archive.read()
        var pinned = start.state
        let index = try #require(pinned.columns.firstIndex { $0.id == .waiting })
        pinned.columns[index].positions = [child.id]
        pinned.columns[index].limit = pinned.columns[index].positions.count
        let before = try archive.save(pinned, replacing: start, store: store, version: version)
        let oldScope = try scope(.init())
        let original = try TaskBoardProjection(scope: oldScope, state: before.state)
        let moved = try original.moving(child.id, to: .queue, before: nil)
        let saved = try archive.save(moved, replacing: before, store: store, version: version)
        let undo = TaskBoardUndo(instance: child.id, version: version, enabled: true, before: before.state, after: saved.state)
        let updated = try scope(.init(waitingTag: F.wait.id))
        let current = try TaskBoardProjection(scope: updated, state: saved.state)
        #expect(current.location[remote.id] == .waiting && current.lanes[index].full)
        #expect(throws: Problem.self) { try undo.restoring(saved.state, scope: updated, projection: current) }
        try archive.check(saved)
    }

    @Test func moveGuardsAndAutomaticNeighbours() throws {
        var first = PlanItem(title:"可见一")
        let second = PlanItem(title:"未显示")
        let third = PlanItem(title:"可见三")
        let extra = PlanItem(title:"可见四", status:.doing)
        var state = TaskBoardState()
        state.columns[0].limit = 3
        let scope = try TaskBoardScope(items:[first,second,third,extra], catalog:nil,
                                       version:UUID(), enabled:false, now:F.now)
        let view = try TaskBoardProjection(scope:scope,state:state,query:"可见")
        #expect(throws: Problem.self) { try view.moving(extra.id,to:.queue,before:nil) }
        #expect(throws: Problem.self) { try view.moving(first.id,to:.queue,before:second.id) }
        #expect(throws: Problem.self) { try view.moving(second.id,to:.doing,before:nil) }
        #expect(throws: Problem.self) { try view.moving(first.id,to:.doing,before:third.id) }
        #expect(throws: Problem.self) { try view.moving(first.id,to:.queue,before:first.id) }
        #expect(try view.moving(third.id,to:.queue,before:nil) == state)
        let sorted = try view.moving(third.id,to:.queue,before:first.id)
        let all = try TaskBoardProjection(scope:scope,state:sorted)
        #expect(all.lanes[0].all == [third.id,first.id,second.id])
        let moved = try all.moving(second.id,to:.review,before:nil)
        first.status = .doing
        let later = try TaskBoardScope(items:[first,second,third,extra], catalog:nil,
                                       version:UUID(), enabled:false, now:F.now)
        let projected = try TaskBoardProjection(scope:later,state:moved)
        #expect(projected.lanes[0].all == [third.id])
        #expect(projected.lanes[1].all == [first.id,extra.id])
        #expect(projected.location[second.id] == .review)
        let regrouped = try projected.moving(first.id,to:.doing,before:nil)
        let final = try TaskBoardProjection(scope:later,state:regrouped)
        #expect(final.lanes[1].all == [extra.id,first.id])
        #expect(!regrouped.columns[0].positions.contains(first.id))
        var malformed = regrouped
        malformed.columns[0].followsStatus = [second.id]
        #expect(throws: Problem.self) { try malformed.validate() }
        malformed.columns[1].followsStatus = [first.id,first.id]
        #expect(throws: Problem.self) { try malformed.validate() }
    }

    @Test func onlyOneCurrentDragIsAccepted() throws {
        let session = UUID(), id = UUID()
        let token = TaskBoardTransfer(boardSession:session,instance:id)
        #expect(try TaskBoardTransfer.resolve([token],on:session) == id)
        #expect(throws: Problem.self) { try TaskBoardTransfer.resolve([],on:session) }
        #expect(throws: Problem.self) { try TaskBoardTransfer.resolve([token,token],on:session) }
        #expect(throws: Problem.self) { try TaskBoardTransfer.resolve([token],on:UUID()) }
        let bytes = try JSONEncoder().encode(token)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(PlanDragPayload.self,from:bytes) }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(PlanQuadrantTransfer.self,from:bytes) }
    }

    @MainActor @Test func undoIsBoundToSavedBoardAndPlan() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let store = PlanStore(home:home), task = PlanItem(title:"本机")
        try store.save(task,replacing:nil)
        let version = store.generation
        let scope = try TaskBoardScope(items:store.items,catalog:nil,version:version,enabled:false,now:F.now)
        let archive = TaskBoardArchive(home:home), before = try archive.read()
        let p = try TaskBoardProjection(scope:scope,state:before.state)
        let moved = try p.moving(task.id,to:.review,before:nil)
        let after = try archive.save(moved,replacing:before,store:store,version:version)
        let undo = TaskBoardUndo(instance:task.id,version:version,enabled:false,before:before.state,after:after.state)
        let q = try TaskBoardProjection(scope:scope,state:after.state)
        #expect(q.location[task.id] == .review)
        let other = try TaskBoardScope(items:store.items,catalog:nil,version:UUID(),enabled:false,now:F.now)
        #expect(throws: Problem.self) { try undo.restoring(after.state,scope:other,projection:q) }
        let excluded = try TaskBoardProjection(scope:scope,state:after.state,query:"无匹配")
        #expect(throws: Problem.self) { try undo.restoring(after.state,scope:scope,projection:excluded) }
        let previous = try undo.restoring(after.state,scope:scope,projection:q)
        let saved = try archive.save(previous,replacing:after,store:store,version:version)
        #expect(saved.state.columns == before.state.columns)
        #expect(saved.state.revision != after.state.revision)
        #expect(throws: Problem.self) { try undo.restoring(saved.state,scope:scope,projection:q) }
        #expect(throws: Problem.self) { try archive.save(previous,replacing:after,store:store,version:version) }
        #expect(store.generation == version)
        #expect(PlanStore(home:home).items == [task])
    }
}

extension TaskBoardProjectionTests {
    @Test func maximumBoardRoundTrip() throws {
        let rows = (0..<PlanPolicy.maxRemote).map { F.item("id\($0)") }
        let local = (rows.count..<PlanPolicy.maxItems).map { PlanItem(title:"local\($0)") }
        let scope = try TaskBoardScope(items:rows+local,catalog:F.catalog(rows),
                                      version:UUID(),enabled:true,now:F.now)
        var state = TaskBoardState()
        state.columns[0].limit = PlanPolicy.maxItems
        let board = try TaskBoardProjection(scope:scope,state:state,query:"local")
        #expect(board.lanes[0].full && board.lanes[0].shown.count == local.count)
        let period = TaskBoardPeriod(focus: F.now, subset: .unscheduled)
        let backlog = try TaskBoardProjection(scope: scope, state: state, period: period)
        #expect(backlog.summary.total == .zero && backlog.summary.unscheduled == PlanPolicy.maxItems)
        #expect(backlog.displayed.count == PlanPolicy.maxItems && backlog.lanes[0].full)
        let first = try #require(local.first?.id), last = try #require(local.last?.id)
        let sorted = try board.moving(last,to:.queue,before:first)
        let data = try JSONEncoder().encode(sorted)
        #expect(data.count < TaskBoardPolicy.maxBytes)
        let persisted = try JSONDecoder().decode(TaskBoardState.self,from:data)
        let restored = try TaskBoardProjection(scope:scope,state:persisted)
        #expect(restored.lanes[0].all.count == PlanPolicy.maxItems)
        #expect(restored.ordinal[last] == rows.count)
        #expect(restored.ordinal[first] == rows.count + 1)
        #expect(restored.lanes[0].all.prefix(rows.count).elementsEqual(rows.map(\.id)))
    }
}
