import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("看板展示顺序、键盘范围与在制名额")
struct BoardPresentationIntegrationTests {
    private typealias Remote = ActionFixture
    private enum Sample {
        static let first = "Alpha", middle = "Bravo", last = "Charlie"
        static let group = "练习", peer = "阅读", completed = "已复习"
        static let external = "external", incoming = "incoming"
        static let long = 90, short = 30
        static let nextDay = 1
        static let limit = 10, below = 7, near = 8, above = 11
    }

    @Test("切换展示预设只调整可见次序，手动位置和跟随状态不变")
    func manualOrder() throws {
        let today = PlanPolicy.calendar.startOfDay(for: Remote.now)
        let tomorrow = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Sample.nextDay, to: today))
        let early = PlanItem(title: Sample.first, due: today, project: try .local(Sample.first),
                             estimatedMinutes: Sample.long)
        let late = PlanItem(title: Sample.last, due: tomorrow, project: try .local(Sample.last),
                            estimatedMinutes: Sample.short)
        let scope = try TaskBoardScope(items: [early, late], catalog: nil, version: UUID(), enabled: false,
                                       now: Remote.now)
        var state = TaskBoardState()
        let queue = try #require(state.columns.firstIndex { $0.id == .queue })
        state.columns[queue].positions = [late.id, early.id]
        state.columns[queue].followsStatus = [early.id]
        let manual = try TaskBoardProjection(scope: scope, state: state)
        #expect(manual.lanes[queue].shown == [late.id, early.id])
        for preset in [TaskBoardSortPreset.deadline, .project, .longest] {
            let sorted = try TaskBoardProjection(scope: scope, state: state, sort: preset)
            let lane = try #require(sorted.lanes.first { $0.id == .queue })
            #expect(lane.shown == [early.id, late.id])
            #expect(lane.all == [late.id, early.id])
            #expect(lane.column == state.columns[queue])
            #expect(sorted.automaticTargets == manual.automaticTargets && sorted.location == manual.location)
            #expect(throws: Problem.self) { try sorted.moving(early.id, to: .queue, before: late.id) }
            #expect(throws: Problem.self) { try sorted.moving(early.id, to: .doing, before: nil) }
        }
        let changed = try manual.moving(early.id, to: .queue, before: late.id)
        #expect(changed.columns[queue].positions == [early.id, late.id])
    }

    @Test("预设排序下首次归列仅追加到目标列手动末尾，不改已有顺序、跟随状态或普通移动限制")
    func initialPlacementUnderSortedPreset() throws {
        let early = PlanItem(title: Sample.first)
        let late = PlanItem(title: Sample.last)
        let created = PlanItem(title: Sample.incoming, status: .doing)
        let done = PlanItem(title: Sample.completed, status: .done, completed: Remote.now)
        let scope = try TaskBoardScope(items: [early, late, created, done], catalog: nil, version: UUID(), enabled: false,
                                       now: Remote.now)
        var state = TaskBoardState()
        let queue = try #require(state.columns.firstIndex { $0.id == .queue })
        let doing = try #require(state.columns.firstIndex { $0.id == .doing })
        state.columns[queue].positions = [late.id, early.id]
        state.columns[queue].followsStatus = [early.id]

        for preset in [TaskBoardSortPreset.title, .manual] {
            let projected = try TaskBoardProjection(scope: scope, state: state, sort: preset)
            let before = try #require(projected.lanes.first { $0.id == .queue })
            #expect(before.shown == (preset == .title ? [early.id, late.id] : [late.id, early.id]))
            if preset != .manual {
                #expect(throws: Problem.self) { try projected.moving(created.id, to: .queue, before: nil) }
                #expect(throws: Problem.self) { try projected.moving(early.id, to: .queue, before: late.id) }
            }
            #expect(try projected.placingCreated(early.id, in: .queue) == state)
            #expect(throws: Problem.self) { try projected.placingCreated(done.id, in: .queue) }
            let filtered = try TaskBoardProjection(scope: scope, state: state, query: Sample.first, sort: preset)
            #expect(filtered.location[created.id] == .doing && !filtered.displayed.contains(created.id))
            #expect(throws: Problem.self) { try filtered.placingCreated(created.id, in: .queue) }

            let placed = try projected.placingCreated(created.id, in: .queue)
            #expect(placed.columns[queue].positions == [late.id, early.id, created.id])
            #expect(placed.columns[queue].followsStatus == [early.id])
            #expect(placed.columns[doing].positions.isEmpty)

            let manual = try TaskBoardProjection(scope: scope, state: placed, sort: .manual)
            let after = try #require(manual.lanes.first { $0.id == .queue })
            #expect(after.shown == [late.id, early.id, created.id])
            #expect(after.all == [late.id, early.id, created.id])
            #expect(manual.location[created.id] == .queue)
            #expect(manual.automaticTargets[created.id] == .doing)
        }

        var fullState = state
        fullState.columns[queue].limit = state.columns[queue].positions.count
        let full = try TaskBoardProjection(scope: scope, state: fullState, sort: .title)
        #expect(throws: Problem.self) { try full.placingCreated(created.id, in: .queue) }
        #expect(try full.placingCreated(early.id, in: .queue) == fullState)
    }

    @Test("交错排序后按渲染的父子顺序移动和多选，折叠与隐藏完成列同时生效")
    func renderedNavigation() throws {
        let group = PlanItem(title: Sample.group)
        let peer = PlanItem(title: Sample.peer)
        let first = PlanItem(title: Sample.first, localParentID: group.id)
        let middle = PlanItem(title: Sample.middle, localParentID: peer.id)
        let last = PlanItem(title: Sample.last, localParentID: group.id)
        let done = PlanItem(title: Sample.completed, status: .done, completed: Remote.now,
                            localParentID: group.id)
        let scope = try TaskBoardScope(items: [group, peer, last, middle, first, done], catalog: nil,
                                       version: UUID(), enabled: false, now: Remote.now)
        let projection = try TaskBoardProjection(scope: scope, state: .init(), sort: .title)
        let queue = try #require(projection.lanes.first { $0.id == .queue })
        #expect(queue.shown == [first.id, middle.id, last.id])
        let layout = try TaskBoardKeyboardLayout(projection: projection)
        #expect(layout.cards == [first.id, last.id, middle.id, done.id])
        #expect(try layout.move(first.id, direction: .down) == last.id)
        #expect(try layout.range(from: first.id, to: last.id) == [first.id, last.id])
        var folds = TaskBoardFolds()
        folds.toggle(group.id, in: .queue)
        let collapsed = try TaskBoardKeyboardLayout(projection: projection, folds: folds)
        #expect(collapsed.cards == [middle.id, done.id])
        #expect(try collapsed.move(middle.id, direction: .right) == done.id)
        #expect(throws: TaskBoardKeyboardError.unknownCard(first.id)) {
            try collapsed.position(of: first.id)
        }
        let hidden = try TaskBoardKeyboardLayout(projection: projection, folds: folds, showDone: false)
        #expect(hidden.cards == [middle.id])
        #expect(try hidden.move(middle.id, direction: .right) == middle.id)
        #expect(!hidden.lanes.contains { $0.id == .completed })
    }

    @Test("搜索和来源筛选不释放在制名额，工作范围排除或扩展停用后不计外部卡片")
    func filteredLimit() throws {
        let remote = Remote.item(Sample.external)
        let catalog = Remote.catalog([remote])
        let local = PlanItem(title: Sample.first)
        let incoming = PlanItem(title: Sample.incoming, status: .doing)
        var state = TaskBoardState()
        let queue = try #require(state.columns.firstIndex { $0.id == .queue })
        state.columns[queue].limit = [local, remote].count
        func board(enabled: Bool, restricted: Bool = false, source: PlanOrigin? = nil,
                   query: String = "") throws -> TaskBoardProjection {
            var preferences = PlanPreferences()
            if restricted { preferences.workScope.excludedProjects = [Remote.facet.id] }
            let scope = try TaskBoardScope(items: [remote, local, incoming], catalog: catalog, version: UUID(),
                                           enabled: enabled, preferences: preferences,
                                           filter: .init(source: source), now: Remote.now)
            return try TaskBoardProjection(scope: scope, state: state, query: query)
        }
        let searched = try board(enabled: true, query: Sample.first)
        #expect(searched.lanes[queue].shown == [local.id] && searched.lanes[queue].full)
        let filtered = try board(enabled: true, source: .local)
        #expect(filtered.lanes[queue].shown == [local.id] && filtered.lanes[queue].full)
        #expect(throws: Problem.self) { try filtered.moving(incoming.id, to: .queue, before: nil) }
        for limited in [try board(enabled: false), try board(enabled: true, restricted: true)] {
            #expect(limited.lanes[queue].all == [local.id] && !limited.lanes[queue].full)
            #expect(!limited.displayed.contains(remote.id))
            let next = try limited.moving(incoming.id, to: .queue, before: nil)
            #expect(next.columns[queue].positions.contains(incoming.id))
        }
    }

    @MainActor @Test("在制提示区分无上限、低于八成、达到八成、已满和超过上限")
    func laneLoad() {
        func level(_ count: Int, limit: Int? = Sample.limit) -> TaskBoardLaneLoad.Level {
            TaskBoardLaneLoad(count: count, limit: limit, estimate: Sample.long).level
        }
        #expect(level(Sample.above, limit: nil) == .normal)
        #expect(level(Sample.below) == .normal)
        #expect(level(Sample.near) == .near)
        #expect(level(Sample.limit) == .full)
        #expect(level(Sample.above) == .over)
    }
}
