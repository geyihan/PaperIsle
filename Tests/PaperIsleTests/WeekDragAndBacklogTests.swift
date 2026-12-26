import Foundation
import SwiftUI
import IsleCore
import Testing
@testable import PaperIsle

@Suite("周视图轻拖拽、待排任务栏与本周重点")
struct WeekDragAndBacklogTests {
    private let calendar = PlanPolicy.calendar
    private let monday: Date
    private let tuesday: Date
    private let wednesday: Date
    private let lastFriday: Date

    init() throws {
        monday = try WeekPolicy.decode("2026-12-28")
        tuesday = try #require(calendar.date(byAdding: .day, value: 1, to: monday))
        wednesday = try #require(calendar.date(byAdding: .day, value: 2, to: monday))
        lastFriday = try #require(calendar.date(byAdding: .day, value: -3, to: monday))
    }

    private func isolated(_ run: @MainActor (PlanStore) throws -> Void) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try await MainActor.run { try run(PlanStore(home: root)) }
    }

    @Test("过期拖拽载荷与超截止日拖拽均被拒绝，合法本机拖拽支持改原因与单步撤销")
    func dragValidationAndQuickMoveUndo() async throws {
        try await isolated { store in
            let task = PlanItem(title: "接口联调", planned: monday, due: tuesday)
            try store.save(task, replacing: nil)
            let saved = try #require(store.items.first)
            let version = store.generation
            let access = GanttMove.Access(catalog: nil, items: store.items)

            // Stale generation payload must be rejected.
            let stale = PlanDragPayload(sessionID: UUID(), storeGeneration: UUID(), taskID: saved.id, fromBacklog: false)
            #expect(throws: Problem.self) {
                _ = try WeekDragProposal.validate(payload: stale, targetDay: tuesday, items: store.items,
                                                  currentGeneration: version, access: access)
            }

            // Dropping past due date must be rejected.
            let validPayload = PlanDragPayload(sessionID: UUID(), storeGeneration: version, taskID: saved.id, fromBacklog: false)
            #expect(throws: Problem.self) {
                _ = try WeekDragProposal.validate(payload: validPayload, targetDay: wednesday, items: store.items,
                                                  currentGeneration: version, access: access)
            }

            // Same-day drop is a no-op (nil).
            let noop = try WeekDragProposal.validate(payload: validPayload, targetDay: monday, items: store.items,
                                                     currentGeneration: version, access: access)
            #expect(noop == nil)

            // Valid drop to Tuesday succeeds, supports reason edit and full undo.
            let proposal = try #require(try WeekDragProposal.validate(
                payload: validPayload, targetDay: tuesday, items: store.items,
                currentGeneration: version, access: access
            ))
            let token = try store.quickMove(proposal.item, to: proposal.targetDay, reason: proposal.defaultReason, version: proposal.version)
            #expect(store.items.first?.planned == tuesday)
            #expect(store.items.first?.moves.count == 1 && store.items.first?.moves.last?.reason == "周内调整")

            let updatedToken = try store.updateQuickMoveReason(token, reason: "客户会议顺延")
            #expect(store.items.first?.moves.last?.reason == "客户会议顺延")

            try store.undoQuickMove(updatedToken)
            #expect(store.items.first?.planned == monday && store.items.first?.moves.isEmpty == true)
        }
    }

    @Test("待排任务栏准确分区、遵循范围与客户过滤，排除随上级子任务")
    func backlogFilteringAndScopeIsolation() throws {
        let folder = OmniCatalog.Folder(id: "f1", name: "青禾书店", parentID: nil)
        let otherFolder = OmniCatalog.Folder(id: "f2", name: "其他客户", parentID: nil)
        let p1 = OmniCatalog.Project(id: "p1", name: "交付", folderID: folder.id)
        let p2 = OmniCatalog.Project(id: "p2", name: "维保", folderID: otherFolder.id)
        let f1 = PlanFacet(id: "p1", path: ["青禾书店", "交付"])
        let f2 = PlanFacet(id: "p2", path: ["其他客户", "维保"])

        let unscheduled = PlanItem(title: "未排期项", origin: .omniFocus, project: f1, remoteID: "r_unsched")
        let dueSoon = PlanItem(title: "三天内截止", origin: .omniFocus, due: wednesday, project: f1, remoteID: "r_soon")
        let overdue = PlanItem(title: "上周遗留", origin: .omniFocus, planned: lastFriday, project: f1,
                               remoteID: "r_over", remotePlan: lastFriday)
        let parent = PlanItem(title: "本周父任务", origin: .omniFocus, planned: monday, project: f1,
                              remoteID: "r_parent", remotePlan: monday)
        let follower = PlanItem(title: "随上级子项", origin: .omniFocus, project: f1, remoteID: "r_child")
        let otherCustomer = PlanItem(title: "他客未排期", origin: .omniFocus, project: f2, remoteID: "r_other")

        let all = [unscheduled, dueSoon, overdue, parent, follower, otherCustomer]
        let catalog = OmniCatalog(
            folders: [folder, otherFolder],
            projects: [p1, p2],
            taskIDs: all.compactMap(\.remoteID),
            parents: ["r_child": "r_parent"],
            tags: [],
            plannedDates: ["r_over": lastFriday, "r_parent": monday],
            displayOnly: [],
            completionStates: Dictionary(uniqueKeysWithValues: all.compactMap(\.remoteID).map {
                ($0, OmniCatalog.CompletionState(repeating: false, past: false, modified: nil))
            })
        )

        var filter = PlanFilter(scope: .week, focus: monday)
        filter.customer = OmniCustomerScope(folderID: folder.id, sources: .omni)

        let unschedRows = try WeekBacklogModel.items(
            in: all, weekStart: monday, today: monday, filter: .unscheduled,
            catalog: catalog, preferences: .init(), planFilter: filter
        )
        // Follower and otherCustomer must be excluded; unscheduled & dueSoon included.
        #expect(Set(unschedRows.map(\.id)) == Set([unscheduled.id, dueSoon.id]))

        let soonRows = try WeekBacklogModel.items(
            in: all, weekStart: monday, today: monday, filter: .dueSoon,
            catalog: catalog, preferences: .init(), planFilter: filter
        )
        #expect(soonRows.map(\.id) == [dueSoon.id])

        let overdueRows = try WeekBacklogModel.items(
            in: all, weekStart: monday, today: monday, filter: .overdue,
            catalog: catalog, preferences: .init(), planFilter: filter
        )
        #expect(overdueRows.map(\.id) == [overdue.id])

        let searchRows = try WeekBacklogModel.items(
            in: all, weekStart: monday, today: monday, filter: .unscheduled, query: "三天",
            catalog: catalog, preferences: .init(), planFilter: filter
        )
        #expect(searchRows.map(\.id) == [dueSoon.id])
    }

    @Test("本周重点限 3 项并去重，周报仅输出当前客户范围内的重点且不改原完成率口径")
    func weeklyFocusTrimAndScopedReport() async throws {
        let ids = (0..<5).map { _ in UUID() }
        #expect(WeekFocusModel.trimmed([ids[0], ids[0], ids[1], ids[2], ids[3]]) == [ids[0], ids[1], ids[2]])

        try await isolated { store in
            let tasks = (1...4).map { PlanItem(title: "重点 \($0)", planned: monday) }
            for task in tasks { try store.save(task, replacing: nil) }
            let saved = store.items
            for task in saved.prefix(3) {
                #expect(try store.toggleWeeklyFocus(task.id, weekStart: monday) == true)
            }
            // Adding a 4th focus task must fail.
            #expect(throws: Problem.self) {
                _ = try store.toggleWeeklyFocus(saved[3].id, weekStart: monday)
            }
            // Removing one succeeds and allows adding another.
            #expect(try store.toggleWeeklyFocus(saved[0].id, weekStart: monday) == false)
            #expect(try store.toggleWeeklyFocus(saved[3].id, weekStart: monday) == true)
            #expect(WeekFocusModel.resolved(for: monday, preferences: store.preferences, items: store.items).count == 3)
        }

        // Scoped WorkWeekReport includes only in-scope focus items and keeps stats unchanged.
        let folderA = OmniCatalog.Folder(id: "fa", name: "客户甲", parentID: nil)
        let folderB = OmniCatalog.Folder(id: "fb", name: "客户乙", parentID: nil)
        let projA = OmniCatalog.Project(id: "pa", name: "实施", folderID: folderA.id)
        let projB = OmniCatalog.Project(id: "pb", name: "维护", folderID: folderB.id)
        let facetA = PlanFacet(id: "pa", path: ["客户甲", "实施"])
        let facetB = PlanFacet(id: "pb", path: ["客户乙", "维护"])

        let inScopeDone = PlanItem(title: "甲核心交付", origin: .omniFocus, status: .done, planned: monday,
                                   original: monday, completed: tuesday, project: facetA,
                                   remoteID: "ra", remotePlan: monday)
        let outScope = PlanItem(title: "乙机密事项", origin: .omniFocus, status: .todo, planned: monday,
                                original: monday, project: facetB, remoteID: "rb", remotePlan: monday)
        let catalog = OmniCatalog(
            folders: [folderA, folderB], projects: [projA, projB],
            taskIDs: ["ra", "rb"], parents: [:], tags: [],
            plannedDates: ["ra": monday, "rb": monday], displayOnly: [],
            completionStates: [
                "ra": .init(repeating: false, past: false, modified: nil),
                "rb": .init(repeating: false, past: false, modified: nil)
            ]
        )
        let filter = OmniTodayIndex.Filter(folderID: folderA.id)
        let week = try WorkWeek.make(
            items: [inScopeDone, outScope], catalog: catalog, filter: filter,
            start: monday, now: wednesday, focusIDs: [inScopeDone.id, outScope.id]
        )
        #expect(week.weeklyFocus.map(\.id) == [inScopeDone.id])
        #expect(week.stats.total == 1 && week.stats.finished == 1)
        let report = try WorkWeekReport(week: week).make(WorkWeekDraft(start: monday))
        #expect(report.markdown.contains("## 本周重点进展"))
        #expect(report.markdown.contains("甲核心交付"))
        #expect(!report.markdown.contains("乙机密事项"))
    }

    @MainActor
    @Test("周视图双指标列头与窄窗边界保持稳定不溢出")
    func narrowWindowDualHeaderBounds() throws {
        let filter = PlanFilter(scope: .week, focus: monday)
        let item = PlanItem(title: "宽标题测试项", planned: monday, original: monday, estimatedMinutes: 420)
        let projection = try PlanProjection.make(items: [item], preferences: .init(), filter: filter)
        #expect(projection.dayCapacities[monday]?.isOverloaded == true)
        let view = PlanCalendarView(
            scope: .week, days: projection.days, focus: monday, today: monday, group: .tag,
            selectDay: { _ in }, add: { _ in }, edit: { _ in }, toggle: { _ in }, reveal: { _ in },
            dayCapacities: projection.dayCapacities, availabilities: projection.availabilities
        )
        let narrow = CGSize(width: 840, height: 504)
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(narrow)
        var renderedSize: CGSize?
        renderer.render { value, _ in renderedSize = value }
        #expect(renderedSize == narrow)
    }
}
