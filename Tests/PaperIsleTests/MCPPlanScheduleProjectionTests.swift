import Foundation
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@Suite("任务排期授权与预览")
struct MCPPlanScheduleProjectionTests {
    private typealias Fixture = ActionFixture
    private typealias Right = MCPAccess.PlanGrant.Capability

    private enum Sample {
        static let task = "active", parent = "group", child = "child", local = "私人事项"
        static let remoteClock = PlanClock(hour: 8, minute: 45), remoteEstimate = 60
        static let manualClock = PlanClock(hour: 11, minute: 15), manualEstimate = 90
        static let projects = [Fixture.facet.id]
        static let rights: [Right] = [.tasks, .schedule]
    }

    @Test("不能单独开启排期，关闭任务后重新开启也不恢复排期")
    func consent() {
        var choices = MCPPlanAuthorization.Choices(projects: Sample.projects)
        choices.set(.schedule, enabled: true)
        #expect(!choices.ready && choices.rights.isEmpty)
        choices.set(.tasks, enabled: true)
        #expect(choices.ready && choices.rights == [.tasks])
        choices.set(.schedule, enabled: true)
        #expect(choices.ready && choices.rights == Set(Sample.rights))
        choices.set(.proposals, enabled: true)
        choices.set(.tasks, enabled: false)
        #expect(choices.ready && choices.rights == [.proposals])
        choices.set(.tasks, enabled: true)
        #expect(!choices.rights.contains(.schedule))
    }

    @Test("仅导出末级任务自己的排期，未授权排期时保持原来的投影")
    func authorization() throws {
        var parent = Fixture.item(Sample.parent)
        parent.due = Fixture.now
        parent.estimatedMinutes = Sample.remoteEstimate
        let child = Fixture.item(Sample.child)
        var local = PlanItem(title: Sample.local)
        local.due = Fixture.now
        let catalog = Fixture.catalog([parent, child], parents: [Sample.child: Sample.parent])
        let view = try MCPPlanProjection(items: [parent, child, local], catalog: catalog,
                                         work: .init(), customer: nil, enabled: true)
        for invalid in [[Right.schedule], [.schedule, .review], [.proposals, .schedule]] {
            #expect(throws: Problem.self) { try view.export(projects: Sample.projects, capabilities: invalid) }
        }
        let rows = try view.export(projects: Sample.projects, capabilities: Sample.rights).tasks
        #expect(rows.map(\.title) == [Sample.child])
        #expect(rows.first?.schedule == nil)
    }

    @Test("沿用日程表的时刻和估时，手动改日后不沿用原来的同步时刻")
    func timeline() throws {
        let day = PlanPolicy.calendar.startOfDay(for: Fixture.now)
        let next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: WeekPolicy.next, to: day))
        var task = Fixture.item(Sample.task)
        task.remotePlan = day
        task.planned = day
        task.due = next
        var catalog = Fixture.catalog([task])
        let exact = try #require(Sample.remoteClock.exactDate(on: day))
        catalog.plannedDates?[Sample.task] = exact
        catalog.taskMeta?[Sample.task] = .init(estimatedMinutes: Sample.remoteEstimate)
        func project(_ rights: [Right]) throws -> MCPAccess.PlanSchedule? {
            let view = try MCPPlanProjection(items: [task], catalog: catalog, work: .init(), customer: nil, enabled: true)
            return try view.export(projects: Sample.projects, capabilities: rights).tasks.first?.schedule
        }
        #expect(try project([.tasks]) == nil)
        let synced = try #require(try project(Sample.rights))
        #expect(synced.plannedDay == WeekPolicy.key(day))
        #expect(synced.plannedTime == Sample.remoteClock.label)
        #expect(synced.dueAt == MCPTime.format(next))
        #expect(synced.estimatedMinutes == Sample.remoteEstimate)

        task.planned = next
        let moved = try #require(try project(Sample.rights))
        #expect(moved.plannedDay == WeekPolicy.key(next) && moved.plannedTime == nil)
        task.plannedClock = Sample.manualClock
        task.estimatedMinutes = Sample.manualEstimate
        let manual = try #require(try project(Sample.rights))
        #expect(manual.plannedTime == Sample.manualClock.label)
        #expect(manual.estimatedMinutes == Sample.manualEstimate)
    }
}
