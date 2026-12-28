import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("手动排期的任务冲突")
struct PlannerTimeConflictsTests {
    private enum Fixture {
        static let day = PlanPolicy.calendar.startOfDay(for: ActionFixture.now)
        static let start = PlanClock(hour: 9, minute: .zero)
        static let next = PlanClock(hour: 10, minute: .zero)
        static let evening = PlanClock(hour: 23, minute: 30)
        static let midnight = PlanClock(hour: .zero, minute: .zero)
        static let hour = PlanClock.minutesPerHour
        static let source = PlanItem(title: "学习计划", planned: day, plannedClock: start, estimatedMinutes: hour)
        static let remoteID = "study"
    }
    private typealias F = Fixture

    private func proposal(_ item: PlanItem = F.source, day: Date = F.day, clock: PlanClock? = F.start,
                          minutes: Int? = nil) -> DayTimelineTimeProposal {
        .init(item: item, targetDay: day, targetClock: clock, targetEstimatedMinutes: minutes, version: UUID())
    }

    private func notice(_ input: DayTimelineTimeProposal, others: [PlanItem], preferences: PlanPreferences = .init(),
                        catalog: OmniCatalog? = nil, enabled: Bool = false) throws -> String? {
        try PlannerTimeConflicts.notice(for: input, items: [input.item] + others, preferences: preferences,
                                         catalog: catalog, dependencies: [], omniEnabled: enabled)
    }

    @Test func excludesSelfAndAdjacentBlocksButUsesNewDuration() throws {
        let adjacent = PlanItem(title: "阅读", planned: F.day, plannedClock: F.next)
        #expect(try notice(proposal(), others: [adjacent]) == nil)
        let longer = proposal(minutes: F.hour + PlanCapacitySettings.defaultBlock)
        #expect(try notice(longer, others: [adjacent]) != nil)
        #expect(try notice(proposal(clock: nil), others: [adjacent]) == nil)
    }

    @Test func countsOnlyUnfinishedLeavesOnceWithoutExposingContent() throws {
        let group = PlanItem(title: "课程", planned: F.day, plannedClock: F.start)
        let lesson = PlanItem(title: "外语", status: .doing, planned: F.day, localParentID: group.id,
                              plannedClock: F.start)
        let other = PlanItem(title: "编程", planned: F.day, plannedClock: F.start)
        let excluded = [
            PlanItem(title: "自习", planned: F.day),
            PlanItem(title: "提交", planned: F.day, plannedClock: F.start, milestone: true),
            PlanItem(title: "已完成", status: .done, planned: F.day, completed: F.day, plannedClock: F.start),
            PlanItem(title: "已取消", status: .cancelled, planned: F.day, plannedClock: F.start)
        ]
        #expect(try notice(proposal(), others: excluded) == nil)
        let message = try #require(try notice(proposal(), others: excluded + [group, lesson, other]))
        #expect(message.contains("2 项任务"))
        #expect(![F.source, group, lesson, other].contains(where: { message.contains($0.title) }))
    }

    @Test func scheduledGroupWithoutIndependentlyPlannedChildren() throws {
        let group = PlanItem(title: "课程", planned: F.day, plannedClock: F.start, estimatedMinutes: F.hour)
        var lesson = PlanItem(title: "练习", localParentID: group.id)
        let conflict = try #require(try notice(proposal(), others: [group, lesson]))
        #expect(conflict.contains("1 项任务"))
        #expect(try notice(proposal(clock: F.next), others: [group, lesson]) == nil)
        #expect(throws: Problem.self) { try notice(proposal(group), others: [lesson]) }
        #expect(try notice(proposal(lesson), others: [group]) == nil)
        let nextDay = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: F.day))
        lesson.planned = nextDay
        #expect(try notice(proposal(), others: [group, lesson]) == nil)
        #expect(try notice(proposal(lesson), others: [group]) == nil)
        lesson.status = .done
        lesson.completed = F.day
        #expect(try notice(proposal(), others: [group, lesson]) != nil)
    }

    @Test func remoteGroupUsesOnlyItsLocalClockUntilTheDirectoryIsEnabled() throws {
        let childID = "lesson"
        var group = ActionFixture.item(F.remoteID)
        group.planned = F.day
        group.plannedClock = F.start
        var child = ActionFixture.item(childID)
        let catalog = ActionFixture.catalog([group, child], parents: [childID: F.remoteID])
        #expect(try notice(proposal(), others: [group, child], catalog: catalog) != nil)
        var withoutClock = group
        withoutClock.plannedClock = nil
        #expect(try notice(proposal(), others: [withoutClock, child], catalog: catalog) == nil)
        #expect(try notice(proposal(), others: [group, child], catalog: catalog, enabled: true) != nil)
        #expect(try notice(proposal(child), others: [group], catalog: catalog, enabled: true) == nil)
        var limited = PlanPreferences()
        limited.workScope.excludedProjects = [ActionFixture.facet.id]
        #expect(try notice(proposal(), others: [group, child], preferences: limited, catalog: catalog, enabled: true) == nil)
        child.planned = F.day
        child.plannedClock = F.next
        #expect(try notice(proposal(), others: [group, child], catalog: catalog, enabled: true) == nil)
    }

    @Test func defaultBlockAppliesOnEitherSideAndCrossesMidnight() throws {
        let nextDay = try #require(PlanPolicy.calendar.date(byAdding: .day, value: 1, to: F.day))
        let short = PlanItem(title: "练习", planned: F.day, plannedClock: F.evening)
        let review = PlanItem(title: "复习", planned: nextDay, plannedClock: F.midnight)
        let after = proposal(review, day: nextDay, clock: F.midnight)
        let before = proposal(short, clock: F.evening)
        #expect(try notice(after, others: [short]) == nil)
        let preferences = PlanPreferences(capacitySettings: .init(defaultBlockMinutes: F.hour))
        #expect(try notice(after, others: [short], preferences: preferences) != nil)
        #expect(try notice(before, others: [review], preferences: preferences) != nil)
        var spread = short
        spread.durationDays = 2
        #expect(try notice(after, others: [spread], preferences: preferences) == nil)
        #expect(try notice(proposal(spread, clock: F.evening), others: [review], preferences: preferences) == nil)
    }

    @Test func remoteSecondsRequirePermissionAndProjectAccess() throws {
        var remote = ActionFixture.item(F.remoteID)
        remote.planned = F.day
        remote.remotePlan = F.day
        let start = try #require(F.start.exactDate(on: F.day))
        var catalog = ActionFixture.catalog([remote])
        catalog.plannedDates?[F.remoteID] = start.addingTimeInterval(1)
        catalog.taskMeta?[F.remoteID] = .init(estimatedMinutes: F.hour)
        let target = proposal(clock: F.next)
        #expect(try notice(target, others: [remote], catalog: catalog) == nil)
        #expect(try notice(target, others: [remote], catalog: catalog, enabled: true) != nil)
        let shortened = proposal(remote, minutes: PlanCapacitySettings.defaultBlock)
        let held = try #require(try PlannerTimeConflicts.interval(for: shortened, catalog: catalog, settings: .init()))
        #expect(held.duration == TimeInterval(F.hour) * GanttSlotPlan.secondsPerMinute)
        var limited = PlanPreferences()
        limited.workScope.excludedProjects = [ActionFixture.facet.id]
        #expect(try notice(target, others: [remote], preferences: limited, catalog: catalog, enabled: true) == nil)
    }

    @Test func rejectsStaleSourcesAndInvalidInputs() throws {
        let invalid = proposal(clock: .init(hour: PlanClock.maxHour + 1, minute: .zero))
        #expect(throws: Problem.self) { try notice(invalid, others: []) }
        #expect(throws: Problem.self) { try notice(proposal(minutes: .zero), others: []) }
        var changed = F.source
        changed.plannedClock = F.next
        let replacement = changed
        #expect(throws: Problem.self) {
            try PlannerTimeConflicts.notice(for: proposal(), items: [replacement], preferences: .init(),
                                             catalog: nil, dependencies: [], omniEnabled: false)
        }
    }
}
