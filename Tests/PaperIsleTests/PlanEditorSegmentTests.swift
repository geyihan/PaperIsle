import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("分段任务的编辑与日历显示")
struct PlanEditorSegmentTests {
    private enum Fixture {
        static let day = "2026-12-14"
        static let title = "练习"
        static let other = "整理材料"
        static let morning = PlanClock(hour: 9, minute: .zero)
        static let evening = PlanClock(hour: 19, minute: .zero)
        static let next = 1
        static let gap = 3
        static let block = PlanCapacitySettings.defaultBlock
        static let estimate = 3 * block
        static let root = "练习计划", branch = "专题", alternative = "其他计划"
    }

    private struct PartitionArchive: Encodable {
        let schema = PlanArchivePolicy.sessionSchema
        let preferences = PlanPreferences()
        let weeks = [WeekSnapshot]()
        let items: [PlanItem]
    }

    private func withHierarchy(legacyConflict: Bool = false,
                               run: (PlanStore, URL, PlanItem, PlanItem, PlanItem, PlanItem) throws -> Void) throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: home) }
        let file = home.appending(path: PlanArchivePolicy.file)
        let root = PlanItem(title: F.root, due: legacyConflict ? first : last)
        let branch = PlanItem(title: F.branch, localParentID: root.id)
        let alternative = PlanItem(title: F.alternative, due: first)
        var leaf = task
        leaf.localParentID = branch.id
        let archive = PartitionArchive(items: [root, branch, leaf, alternative])
        try JSONEncoder().encode(archive).write(to: file)
        let store = PlanStore(home: home)
        try #require(store.issue == nil && store.items == archive.items)
        try run(store, file, root, branch, leaf, alternative)
    }

    @Test("上级截止改为末段开始时拒绝，准点结束和同日自然日截止允许")
    func parentDeadline() throws {
        try withHierarchy { store, file, root, _, leaf, _ in
            let baseline = try Data(contentsOf: file)
            let version = store.generation
            let tail = try #require(leaf.scheduleParts?.last).interval()
            var changed = root
            changed.due = tail.start
            #expect(throws: Problem.self) { try store.save(changed, replacing: root) }
            #expect(store.generation == version)
            #expect(try Data(contentsOf: file) == baseline)
            changed.due = tail.end
            try store.save(changed, replacing: root)
            try store.save(root, replacing: changed)
            #expect(store.items.contains(leaf))
        }
    }

    @Test("中间层改挂上级时按最终层级整批验证，前后顺序一致")
    func moveBranch() throws {
        try withHierarchy { store, file, _, branch, leaf, alternative in
            let version = store.generation
            let baseline = try Data(contentsOf: file)
            var moved = branch
            moved.localParentID = alternative.id
            #expect(throws: Problem.self) { try store.save(moved, replacing: branch) }
            var renamed = alternative
            renamed.title = F.other
            let edits = [(before: branch, after: moved, reason: ""),
                         (before: alternative, after: renamed, reason: "")]
            for order in [edits, Array(edits.reversed())] {
                #expect(throws: Problem.self) { try store.commitBatch(order, version: version) }
            }
            #expect(store.generation == version)
            #expect(try Data(contentsOf: file) == baseline)
            renamed.due = last
            try store.commitBatch([(branch, moved, ""), (alternative, renamed, "")], version: version)
            #expect(store.items.contains(moved) && store.items.contains(leaf))
        }
    }

    @Test("老归档的无关继承冲突不拦截其他任务修改或放宽原截止")
    func unrelatedLegacyConflict() throws {
        try withHierarchy(legacyConflict: true) { store, _, root, _, leaf, alternative in
            var unrelated = alternative
            unrelated.due = F.morning.exactDate(on: first)
            try store.save(unrelated, replacing: alternative)
            var relaxed = root
            let later = try #require(PlanPolicy.calendar.date(byAdding: .day, value: F.next, to: first))
            relaxed.due = later
            try store.save(relaxed, replacing: root)
            #expect(store.items.contains(leaf) && store.items.contains(relaxed))
        }
    }

    private typealias F = Fixture
    private let first: Date
    private let last: Date
    private let task: PlanItem

    init() throws {
        let first = try WeekPolicy.decode(F.day)
        let last = try #require(PlanPolicy.calendar.date(byAdding: .day, value: F.gap, to: first))
        var item = PlanItem(title: F.title, original: first, estimatedMinutes: F.estimate)
        try item.setScheduleParts([
            PlanSchedulePart(day: first, clock: F.morning, minutes: F.block),
            PlanSchedulePart(day: first, clock: F.evening, minutes: F.block),
            PlanSchedulePart(day: last, clock: F.evening, minutes: F.block)
        ])
        self.first = first
        self.last = last
        task = item
    }

    @Test("侧栏与快捷菜单不允许单次改期，估时不低于已排分钟")
    func regularEdits() throws {
        let draft = PlanTaskInspectorDraft(task, version: UUID())
        draft.setDay(nil)
        draft.setDay(last)
        #expect(!draft.dirty)
        #expect(draft.form.estimateRange?.lowerBound == F.estimate)
        let match = NaturalDateMatch(cleanedTitle: F.other, plannedDay: last, plannedClock: nil,
                                     estimatedMinutes: nil, ambiguous: false, matchedFragments: [])
        #expect(throws: Problem.self) { try draft.form.applySchedule(match) }
        #expect(draft.form.item == task)
        let choices = QuickRescheduleModel.choices(for: task, today: last)
        #expect(choices.allSatisfy { $0.disabled })
        draft.form.item.estimatedMinutes = F.block
        #expect(throws: Problem.self) { try draft.form.checked() }
        draft.form.item.estimatedMinutes = F.estimate + F.block
        #expect(try draft.form.checked().scheduleParts == task.scheduleParts)
        #expect(InspectorTimeChange(original: task, proposed: draft.form.item, version: UUID(),
                                    omniEnabled: false, settings: .init()) == nil)
    }

    @Test("同日汇总仅计当天各段，最后一段结束前不算超期")
    func dayCard() throws {
        let today = try #require(PlanCalendarReservations(task, on: first))
        let final = try #require(PlanCalendarReservations(task, on: last))
        #expect(today.minutes + final.minutes == F.estimate)
        #expect(final.label == F.evening.label && final.minutes == F.block)
        let after = try #require(PlanPolicy.calendar.date(byAdding: .day, value: F.next, to: last))
        #expect(PlanCalendarReservations(task, on: after) == nil)
        #expect(PlanCalendarMark(item: task, today: last).plannedOverdueDays(isContext: false) == nil)
        #expect(PlanCalendarMark(item: task, today: after).plannedOverdueDays(isContext: false) == F.next)
        var done = task
        done.status = .done
        done.completed = last
        #expect(PlanCalendarMark(item: done, today: after).lateDays == .zero)
    }

    @Test("甘特图取首末段跨度，连锁顺延不覆盖分段任务及下游")
    func gantt() throws {
        let before = PlanItem(title: F.other, planned: first)
        let after = PlanItem(title: F.other, planned: last)
        let items = [before, task, after]
        let access = GanttMove.Access(catalog: nil, items: items)
        #expect(access.canSchedule(task) && !access.canMove(task))
        let span = try #require(GanttScheduleSpan.resolve(for: task, planned: first, catalog: nil))
        #expect(span.estimatedEnd == last)
        let graph = GanttDependencyGraph(items: items, catalog: nil, explicit: [
            PlanDependency(predecessorID: before.id, successorID: task.id),
            PlanDependency(predecessorID: task.id, successorID: after.id)
        ])
        let result = graph.cascadePreview(from: before.id, newEstimatedEnd: last, items: items,
                                          catalog: nil, settings: .init())
        #expect(!result.blocked && result.localChanges.isEmpty)
        #expect(result.impacts.contains { $0.item == after && $0.dependsOnSkipped })
    }
}
