import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("项目档案时间线、里程碑与改期")
struct DossierTimelineTests {
    private typealias Timeline = ProjectDossierTimeline
    private typealias F = Sample

    private enum Sample {
        static let now = ActionFixture.now
        static let day = PlanPolicy.calendar.startOfDay(for: now)
        static let tick = OmniTodayIndex.afterDeadline
        static let future = now.addingTimeInterval(tick)
        static let unit = 1
        static let previewWindows = 2
        static let project = OmniCatalog.Project(id: ActionFixture.facet.id, name: ActionFixture.facet.name,
                                                 folderID: nil, status: .active)
        static let other = OmniCatalog.Project(id: "other", name: project.name, folderID: nil)
        static let renamed = OmniCatalog.Project(id: project.id, name: "更名项目", folderID: nil)
        static let parent = "parent", child = "child", sibling = "sibling", hidden = "hidden", missing = "missing"
        static let tag = PlanFacet(id: "checkpoint", path: ["验收节点"])
        static let settings = PlanCapacitySettings(milestoneTagID: tag.id)
        static let reason = "合成调整记录"
        static let transitionZone = "America/Los_Angeles"
        static let spring = DateComponents(year: 2024, month: 3, day: 10)
        static let autumn = DateComponents(year: 2024, month: 11, day: 3)

        static func before(_ date: Date) -> Date { date.addingTimeInterval(-tick) }

        static func move(_ from: Date?, _ to: Date?, at: Date = Sample.now) -> PlanMove {
            PlanMove(from: from, to: to, reason: reason, at: at)
        }

        static func delivery(_ items: [PlanItem], parents: [String: String] = [:],
                             project: OmniCatalog.Project = Sample.project) throws -> ProjectDelivery {
            let context = ReportContext(kind: .project, date: day, filter: .init(project: .project(project.id)))
            let live = items.filter { !$0.missing }.compactMap(\.remoteID)
            let catalog = OmniCatalog(folders: [], projects: [project, other], taskIDs: live, parents: parents,
                                      tags: [tag], plannedDates: [:], displayOnly: [])
            return try ProjectDelivery(context: context, catalog: catalog, items: items, settings: settings, now: now)
        }

        static func timeline(_ items: [PlanItem]) throws -> Timeline {
            try Timeline(delivery: delivery(items), project: project, items: items, now: now)
        }
    }

    @Test("只保留项目和末级实例的可核实事件，同名项目、失联、取消及父项不重复计入")
    func leafEvidence() throws {
        let review = F.before(F.now), adjustment = F.before(review)
        let created = F.before(adjustment), started = F.before(created)
        var project = F.project
        project.addedAt = started
        project.lastReviewDate = review
        project.nextReviewDate = F.future
        var child = ActionFixture.item(F.child)
        child.reviewID = UUID()
        child.status = .done
        child.completed = F.now
        child.tags = [F.tag]
        child.original = F.day
        child.moves = [F.move(F.day, nil, at: adjustment)]
        var parent = ActionFixture.item(F.parent)
        parent.status = .done
        parent.completed = F.now
        parent.milestone = true
        parent.original = F.day
        parent.moves = child.moves
        var other = ActionFixture.item(F.hidden)
        other.project = PlanFacet(id: F.other.id, path: ActionFixture.facet.path)
        other.status = .done
        other.completed = F.now
        other.milestone = true
        var cancelled = ActionFixture.item(F.sibling)
        cancelled.status = .cancelled
        cancelled.milestone = true
        var missing = ActionFixture.item(F.missing)
        missing.missing = true
        missing.milestone = true
        let items = [parent, child, other, cancelled, missing]
        let delivery = try F.delivery(items, parents: [F.child: F.parent], project: project)
        var metadata = OmniCatalog.TaskMeta()
        metadata.addedAt = created
        let page = try Timeline(delivery: delivery, project: project, items: items, now: F.now,
                                taskMeta: [F.child: metadata, F.parent: metadata, F.hidden: metadata, F.sibling: metadata])
        #expect(page.taskCount == F.unit && page.milestoneCount == F.unit)
        #expect(page.milestones.map(\.id) == [child.reviewIdentity])
        #expect(page.moves.removed == F.unit && page.moves.total == F.unit)
        #expect(page.events.map(\.kind) == [.taskCompleted, .projectReviewed, .scheduleChanged, .taskCreated, .projectCreated])
        #expect(page.events.map(\.date) == [F.now, review, adjustment, created, started])
        #expect(page.eventCount == page.events.count)
        #expect(Set(page.events.compactMap(\.taskID)) == [child.reviewIdentity])
        #expect(page.events.filter { $0.taskID == nil }.allSatisfy { $0.title == project.name })
        let change = try #require(page.changes.first)
        #expect(change.date == adjustment && change.taskID == child.reviewIdentity && change.move == .removed)
        #expect(change.from == child.original && change.to == nil)
    }

    @Test("里程碑沿用交付口径，显式与标签命中只算一次，截止时刻和实际完成时刻独立")
    func milestoneEvidence() throws {
        var done = ActionFixture.item(F.child)
        done.status = .done
        done.completed = F.now
        done.milestone = true
        done.tags = [F.tag]
        done.due = F.before(F.now)
        var pending = ActionFixture.item(F.parent)
        pending.milestone = true
        pending.due = done.due
        pending.planned = F.day
        pending.original = pending.planned
        var exact = ActionFixture.item(F.sibling)
        exact.tags = [F.tag]
        exact.due = F.now
        var ordinary = ActionFixture.item(F.hidden)
        ordinary.due = F.now
        let items = [done, pending, exact, ordinary]
        let page = try F.timeline(items)
        let expected = [pending, exact, done].map(\.reviewIdentity)
        #expect(page.milestoneCount == expected.count && page.milestones.map(\.id) == expected)
        let finished = try #require(page.milestones.first { $0.id == done.id })
        #expect(finished.done && !finished.overdue && finished.completed == F.now)
        let late = try #require(page.milestones.first { $0.id == pending.id })
        #expect(!late.done && late.overdue && late.planned == pending.planned && late.due == pending.due)
        let boundary = try #require(page.milestones.first { $0.id == exact.id })
        #expect(!boundary.overdue && boundary.due == F.now && boundary.completed == nil)
        #expect(page.events.map(\.kind) == [.taskCompleted])
    }

    @Test("首次、撤排、重排和同日调整分列，提前与推迟按自然日分别累计")
    func moveKinds() throws {
        let later = try #require(PlanPolicy.calendar.date(byAdding: .day, value: PlanPolicy.weekDays, to: F.day))
        let sameDay = F.day.addingTimeInterval(F.tick)
        let steps: [(from: Date?, to: Date?, kind: DossierTimelineMoves.Kind)] = [
            (nil, F.day, .first), (F.day, sameDay, .sameDay), (sameDay, later, .later),
            (later, F.day, .earlier), (F.day, nil, .removed), (nil, later, .resumed)
        ]
        var task = ActionFixture.item(F.child)
        task.planned = later
        task.moves = steps.enumerated().map { offset, step in
            let remaining = steps.count - F.unit - offset
            return F.move(step.from, step.to, at: F.now.addingTimeInterval(-TimeInterval(remaining) * F.tick))
        }
        let page = try F.timeline([task])
        let moves = page.moves
        #expect(moves.first == F.unit && moves.resumed == F.unit && moves.removed == F.unit)
        #expect(moves.sameDay == F.unit && moves.earlier == F.unit && moves.later == F.unit)
        #expect(moves.rescheduled == steps.filter { $0.0 != nil }.count)
        #expect(try DossierTimelineMoves.rescheduledCount(for: task, now: F.now) == moves.rescheduled)
        #expect(moves.laterDays == PlanPolicy.weekDays && moves.earlierDays == PlanPolicy.weekDays)
        #expect(moves.total == steps.count && moves.affectedTasks == F.unit && moves.unknown == .zero)
        #expect(page.changes.compactMap(\.move) == steps.reversed().map { $0.kind })
        #expect(page.changes.map(\.date) == task.moves.reversed().map(\.at))
        #expect(page.events.map(\.id) == page.changes.map(\.id))
    }

    @Test("同名实例在同一时刻反复调整，逐次事件标识唯一且重复生成稳定")
    func tiedEvents() throws {
        let tasks = [F.child, F.sibling].map { key in
            var task = ActionFixture.item(key)
            task.title = F.tag.name
            task.reviewID = UUID()
            task.original = F.day
            task.moves = [F.move(F.day, nil), F.move(nil, F.day), F.move(F.day, nil)]
            return task
        }
        let page = try F.timeline(tasks)
        let repeated = try F.timeline(tasks)
        let expected = tasks.flatMap { task in task.moves.map { _ in task.reviewIdentity } }
        #expect(page.events.compactMap(\.taskID) == expected)
        #expect(Set(page.events.map(\.id)).count == expected.count)
        #expect(page.events == repeated.events && page.changes == repeated.changes)
    }

    @Test("日光节约时间切换仍按本地自然日计数，已有原排期排除首次记录")
    func civilDayBoundaries() throws {
        let zone = try #require(TimeZone(identifier: F.transitionZone))
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        var totals = DossierTimelineMoves(zone: zone)
        let transitions = [F.spring, F.autumn]
        for components in transitions {
            let day = try #require(calendar.date(from: components))
            let next = try #require(calendar.date(byAdding: .day, value: F.unit, to: day))
            var task = ActionFixture.item(F.child)
            task.original = day
            task.moves = [F.move(nil, day), F.move(day, next), F.move(next, day)]
            try totals.record(task, now: F.now) { _, _, _ in }
        }
        #expect(totals.first == .zero && totals.resumed == transitions.count)
        #expect(totals.earlierDays == transitions.count && totals.laterDays == transitions.count)
        #expect(totals.affectedTasks == transitions.count)
    }

    @Test("未记录或未来完成时间、未来改期和缺失日期不补造历史")
    func missingEvidence() throws {
        var undated = ActionFixture.item(F.child)
        undated.status = .done
        undated.milestone = true
        undated.original = F.day
        undated.planned = F.day
        undated.moves = [F.move(nil, nil), F.move(F.day, F.day), F.move(F.day, nil, at: F.future)]
        var future = ActionFixture.item(F.sibling)
        future.status = .done
        future.completed = F.future
        future.milestone = true
        let items = [undated, future]
        var project = F.project
        project.addedAt = F.future
        project.lastReviewDate = F.future
        var metadata = OmniCatalog.TaskMeta()
        metadata.addedAt = F.future
        let delivery = try F.delivery(items, project: project)
        let page = try Timeline(delivery: delivery, project: project, items: items, now: F.now,
                                taskMeta: [F.child: metadata])
        #expect(page.undatedCompletions == items.count && page.milestones.count == items.count)
        #expect(page.milestones.allSatisfy { $0.done && $0.completed == nil })
        #expect(page.events.isEmpty && page.eventCount == .zero && page.changes.isEmpty)
        #expect(page.moves.unknown == undated.moves.count && page.moves.total == .zero && page.moves.affectedTasks == .zero)
        #expect(delivery.records.allSatisfy { $0.rescheduled == .zero })
    }

    @Test("三项展示上限分别截断，完整计数与最近事件不受输入顺序影响")
    func independentLimits() throws {
        let largest = max(Timeline.eventLimit, Timeline.milestoneLimit, Timeline.changeLimit)
        let rows = (Int.zero...(largest * F.previewWindows)).map { index in
            var task = ActionFixture.item(F.child + String(index))
            task.milestone = true
            task.original = F.day
            task.moves = [F.move(F.day, nil, at: F.now.addingTimeInterval(-TimeInterval(index) * F.tick))]
            return task
        }
        for count in Set([Timeline.eventLimit, Timeline.milestoneLimit, Timeline.changeLimit, rows.count]) {
            let page = try F.timeline(Array(rows.prefix(count).reversed()))
            #expect(page.taskCount == count && page.eventCount == count && page.milestoneCount == count)
            #expect(page.moves.removed == count && page.moves.affectedTasks == count)
            #expect(page.milestones.count == min(Timeline.milestoneLimit, count))
            #expect(page.events.compactMap(\.taskID) == rows.prefix(min(Timeline.eventLimit, count)).map(\.reviewIdentity))
            #expect(page.changes.compactMap(\.taskID) == rows.prefix(min(Timeline.changeLimit, count)).map(\.reviewIdentity))
        }
    }

    @Test("空档案保留零值，身份缺失、重复和非法日期拒绝构建")
    func rejectedInputs() throws {
        let empty = try F.timeline([])
        #expect(empty.events.isEmpty && empty.milestones.isEmpty && empty.changes.isEmpty)
        #expect(empty.taskCount == .zero && empty.moves.total == .zero)
        let vacant = try F.delivery([])
        var unrelated = F.other
        unrelated.addedAt = F.now
        #expect(throws: Problem.self) {
            try Timeline(delivery: vacant, project: unrelated, items: [], now: F.now)
        }
        let row = ActionFixture.item(F.child)
        let delivery = try F.delivery([row])
        for items in [[], [row, row]] {
            #expect(throws: Problem.self) { try Timeline(delivery: delivery, project: F.project, items: items, now: F.now) }
        }
        for project in [F.other, F.renamed] {
            #expect(throws: Problem.self) { try Timeline(delivery: delivery, project: project, items: [row], now: F.now) }
        }
        for date in [Date.distantPast, .distantFuture, Date(timeIntervalSinceReferenceDate: .nan)] {
            #expect(throws: Problem.self) { try Timeline(delivery: delivery, project: F.project, items: [row], now: date) }
            var invalid = row
            invalid.moves = [F.move(F.day, nil, at: date)]
            var moves = DossierTimelineMoves()
            #expect(throws: Problem.self) { try moves.record(invalid, now: F.now) { _, _, _ in } }
        }
    }
}
