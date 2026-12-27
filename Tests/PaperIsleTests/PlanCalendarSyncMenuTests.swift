import SwiftUI
import Testing
@testable import PaperIsle

@Suite("计划中心日历同步入口")
struct PlanCalendarSyncMenuTests {
    private enum Fixture {
        static let title = "计划任务"
        static let date = "2026-12-28"
        static let clock = PlanClock(hour: 9, minute: 30)
        static let remote = "task"
        static let parent = "parent"
    }

    private let day: Date
    init() throws { day = try WeekPolicy.decode(Fixture.date) }

    private func action(_ items: [PlanItem], origins: Set<PlanOrigin> = [.local],
                        catalog: OmniCatalog? = nil, linked: Set<UUID> = []) -> PlanCalendarSyncAction {
        PlanCalendarSyncAction(origins: origins, catalog: catalog,
                               eligibility: .init(items: items, catalog: catalog, settings: PlanPreferences().effectiveCapacity),
                               linkedOccurrences: linked, open: { _ in })
    }

    @Test("写入来源变化触发快照失效，关闭读取或查看复盘时不建立同步索引")
    func snapshotScope() throws {
        let task = PlanItem(title: Fixture.title, planned: day, original: day, plannedClock: Fixture.clock)
        let version = UUID()
        func snapshot(_ input: PlanRequest) throws -> PlanCalendarSnapshot {
            try PlanCalendarSnapshot(request: input, items: [task], preferences: .init(), libraries: [:],
                                     catalog: nil, dependencies: [], calendar: .init(status: .ready))
        }
        func request(_ scope: PlanScope = .week, read: Bool = true, origins: Set<PlanOrigin> = [.local]) -> PlanRequest {
            PlanRequest(version: version, restricted: false, filter: .init(scope: scope, focus: day),
                        omniEnabled: false, projectDisplay: .automatic, calendarEnabled: read,
                        calendarRevision: version, zone: .current, today: day,
                        timeline: false, backlog: .unscheduled, calendarSyncOrigins: origins)
        }
        let original = request(origins: [])
        let active = request()
        #expect(original != active)
        let disabled = try snapshot(original)
        let enabled = try snapshot(active)
        #expect(disabled.calendarEligibility == nil)
        #expect(enabled.calendarEligibility?.allows(task) == true)
        let withoutRead = try snapshot(request(read: false))
        let history = try snapshot(request(.review))
        #expect(withoutRead.calendarEligibility == nil)
        #expect(history.calendarEligibility == nil)
    }

    @Test("共享任务行默认不提供同步，没有时刻的首次排期不创建日程")
    func localSchedule() {
        #expect(EnvironmentValues().planCalendarSync == nil)
        var task = PlanItem(title: Fixture.title, due: day)
        #expect(!action([task]).allows(task))
        task.planned = day
        #expect(!action([task]).allows(task))
        task.plannedClock = Fixture.clock
        #expect(action([task]).allows(task))
        #expect(!action([task], origins: [.omniFocus]).allows(task))
        let child = PlanItem(title: Fixture.title, planned: day, localParentID: task.id)
        #expect(!action([task, child]).allows(task))
    }

    @Test("已关联的任务完成、取消或移除时刻后仍可核对原日程")
    func reviewExistingLink() {
        for status in PlanStatus.allCases {
            let task = PlanItem(title: Fixture.title, status: status)
            #expect(!action([task]).allows(task))
            #expect(action([task], linked: [task.id]).allows(task))
            #expect(!action([task], origins: [], linked: [task.id]).allows(task))
        }
    }

    @Test("OmniFocus 可沿用原计划时刻，关闭或缺失的副本不提供入口")
    func sourceAccess() throws {
        let source = try catalog()
        let historical = try catalog(pastParent: true)
        var task = PlanItem(title: Fixture.title, origin: .omniFocus, planned: day, remoteID: Fixture.remote,
                            remotePlan: day)
        let available = action([task], origins: [.omniFocus], catalog: source)
        #expect(available.allows(task))
        #expect(!action([task], catalog: source).allows(task))
        #expect(!action([task], origins: [.omniFocus], linked: [task.id]).allows(task))
        #expect(!action([task], origins: [.omniFocus], catalog: historical).allows(task))
        task.missing = true
        #expect(!available.allows(task))
    }

    @Test("重复任务换期后不继承上次执行实例的入口")
    func recurrence() throws {
        let task = PlanItem(reviewID: UUID(), title: Fixture.title, origin: .omniFocus, remoteID: Fixture.remote)
        let source = try catalog()
        #expect(!action([task], origins: [.omniFocus], catalog: source, linked: [task.id]).allows(task))
        #expect(action([task], origins: [.omniFocus], catalog: source, linked: [task.reviewIdentity]).allows(task))
    }

    private func catalog(pastParent: Bool = false) throws -> OmniCatalog {
        let time = try #require(Fixture.clock.exactDate(on: day))
        return OmniCatalog(folders: [], projects: [], taskIDs: [Fixture.parent, Fixture.remote],
                           parents: [Fixture.remote: Fixture.parent], tags: [], plannedDates: [Fixture.remote: time],
                           displayOnly: [], completionStates: [
                            Fixture.parent: .init(repeating: true, past: pastParent, modified: nil),
                            Fixture.remote: .init(repeating: false, past: false, modified: nil)
                           ])
    }
}
