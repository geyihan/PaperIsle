import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("项目进度与所选周实际投入")
struct PlanProjectProgressTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let topic = "示例章节", other = "示例整理", label = "示例标签"
        static let project = PlanFacet(id: "sampleProject", path: [topic])
        static let peer = PlanFacet(id: "anotherProject", path: [topic])
        static let remote = "exampleRemote"
        static let one = 1, two = 2, half = "50%"
        static let legacy = 15, before = 31, after = 44, undated = 7
        static let clock = PlanClock(hour: 10, minute: .zero)
        static let slot = 30
    }
    private typealias S = Sample
    private let start, end: Date

    init() throws {
        let monday = try WeekPolicy.decode(S.monday)
        start = monday
        end = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
    }

    private func crossing(_ day: Date) -> PlanWorkSession {
        PlanWorkSession(kind: .focus, spans: [
            .init(start: day.addingTimeInterval(-Double(S.before)), end: day.addingTimeInterval(Double(S.after)))
        ])
    }

    @Test("跨周分段任务只算一项，日期按实录拆分，历史累计和未归日秒数只计一次")
    func weeklyShares() throws {
        var item = PlanItem(title: S.topic, status: .doing, project: S.project,
                            estimatedMinutes: S.slot * S.two, actualMinutes: S.legacy)
        try item.setScheduleParts([.init(day: start, clock: S.clock, minutes: S.slot),
                                   .init(day: end, clock: S.clock, minutes: S.slot)])
        let first = crossing(start)
        try item.recordWork(first)
        try item.recordWork(first)
        try item.recordWork(.init(kind: .focus, spans: [], undatedSeconds: S.undated))
        let done = PlanItem(title: S.other, status: .done, completed: end, extra: true, project: S.project)
        var other = PlanItem(title: S.other)
        try other.recordWork(crossing(end))
        let cancelled = PlanItem(title: S.other, status: .cancelled, actualMinutes: S.legacy)
        let missing = PlanItem(title: S.other, origin: .omniFocus, remoteID: S.remote,
                               missing: true, actualMinutes: S.legacy)
        let items = [cancelled, missing, done, item, other]
        let report = try PlanProjectProgress(items: items, preferences: .init(), filter: .init(focus: start), now: end)
        #expect(report.rows.count == S.two)
        #expect(report.weekSeconds == S.before + S.after)
        #expect(report.undatedSeconds == S.legacy * PlanWorkPolicy.secondsPerMinute + S.undated)
        let row = try #require(report.rows.first)
        #expect(row.id == S.project.id)
        #expect(row.remaining == [item] && row.finished == S.one && row.rate == S.half)
        #expect(row.weekSeconds == S.after)
        #expect(row.totalSeconds == report.undatedSeconds + S.before + S.after)
        #expect(report.rows.last?.path == PlanGroup.project.unassigned)
        #expect(report.rows.last?.weekSeconds == S.before)
        let following = try PlanProjectProgress(items: items, preferences: .init(), filter: .init(focus: end),
                                                now: end.addingTimeInterval(Double(S.after)))
        #expect(following.weekSeconds == S.after)
        #expect(following.rows.first?.remaining == [other])
        let current = try PlanProjectProgress(items: items, preferences: .init(), filter: .init(focus: end), now: end)
        #expect(current.weekSeconds == .zero)
    }

    @Test("项目行 tasks 保留全部可见任务、隔离同名项目、包含已完成项目且排除取消与失联")
    func rowTasksPreserveCompletedAndIsolatePeers() throws {
        let active = PlanItem(title: S.topic, status: .doing, project: S.project)
        let completed = PlanItem(title: S.other, status: .done, completed: end, extra: true, project: S.project)
        let cancelled = PlanItem(title: S.other, status: .cancelled, project: S.project)
        let missing = PlanItem(title: S.other, origin: .omniFocus, remoteID: S.remote,
                               missing: true, actualMinutes: S.legacy)
        let peerDone = PlanItem(title: S.other, status: .done, completed: end, extra: true, project: S.peer)
        let unassigned = PlanItem(title: S.other)
        let report = try PlanProjectProgress(
            items: [active, completed, cancelled, missing, peerDone, unassigned],
            preferences: .init(), filter: .init(focus: start), now: end
        )
        #expect(Set(report.rows.map(\.id)) == Set([S.project.id, S.peer.id, PlanProjection.unassigned]))
        let first = try #require(report.rows.first(where: { $0.id == S.project.id }))
        let peer = try #require(report.rows.first(where: { $0.id == S.peer.id }))
        let other = try #require(report.rows.first(where: { $0.id == PlanProjection.unassigned }))
        #expect(Set(first.tasks.map(\.id)) == Set([active.id, completed.id]))
        #expect(first.finished == S.one && first.remaining == [active])
        #expect(S.peer.path == S.project.path)
        #expect(peer.path != first.path && peer.id != first.id)
        #expect(peer.remaining.isEmpty && peer.finished == S.one)
        #expect(peer.tasks.map(\.id) == [peerDone.id])
        #expect(other.tasks.map(\.id) == [unassigned.id])
    }

    @Test("项目未完成清单与日历共用排期和实耗状态，打开详情仍传入原任务")
    func projectedStatus() throws {
        let slot = try #require(S.clock.exactDate(on: start))
        let finish = slot.addingTimeInterval(TimeInterval(S.slot * PlanWorkPolicy.secondsPerMinute))
        let pending = PlanItem(title: S.other, planned: start, due: start)
        var scheduled = PlanItem(title: S.topic, planned: start, plannedClock: S.clock, estimatedMinutes: S.slot)
        func progress(_ now: Date) throws -> PlanProjectProgress {
            try PlanProjectProgress(items: [pending, scheduled], preferences: .init(),
                                    filter: .init(focus: start), now: now)
        }
        let before = try progress(start)
        #expect(before.nextExecutionChange == slot && before.rows.first?.remaining.first == pending)
        let during = try progress(slot)
        let row = try #require(during.rows.first)
        #expect(during.nextExecutionChange == finish && row.remaining.first == pending)
        #expect(row.status(for: scheduled) == .todo && scheduled.status == .todo)
        #expect(during.weekSeconds == .zero && row.totalSeconds == .zero)
        let after = try progress(finish)
        #expect(after.nextExecutionChange == nil && after.rows.first?.status(for: scheduled) == .todo)
        try scheduled.recordWork(.init(kind: .manual, spans: [.init(start: slot, end: finish)]))
        let logged = try progress(finish)
        #expect(logged.rows.first?.remaining.first == scheduled)
        #expect(logged.rows.first?.status(for: scheduled) == .doing)
        #expect(logged.weekSeconds == S.slot * PlanWorkPolicy.secondsPerMinute)
    }

    @Test("筛选、依赖和同名项目互不串入，多标签只记一次且未排期任务可见")
    func scope() throws {
        let topic = try PlanFacet.local(S.topic), label = try PlanFacet.local(S.label)
        var item = PlanItem(title: S.topic, project: S.project, tags: [topic, label])
        try item.recordWork(crossing(start))
        let other = PlanItem(title: S.other, project: S.peer, tags: [label], actualMinutes: S.legacy)
        let remote = PlanItem(title: S.other, origin: .omniFocus, tags: [topic], remoteID: S.remote)
        let items = [item, other, remote]
        var filter = PlanFilter(scope: .day, focus: start, source: .local, selected: [topic.id, label.id])
        let progress = try PlanProjectProgress(items: items, preferences: .init(), filter: filter, now: end)
        #expect(progress.weekSeconds == S.after)
        #expect(progress.rows.count == S.two)
        #expect(progress.rows.first?.path != progress.rows.last?.path)
        #expect(progress.rows.first?.remaining == [item])
        let scoped = try PlanProjectProgress(items: items,
            preferences: .init(workRules: .init(excludedProjects: [S.project.id])), filter: filter, now: end)
        #expect(scoped.rows.flatMap(\.remaining) == [other])
        #expect(scoped.weekSeconds == .zero && scoped.undatedSeconds == S.legacy * PlanWorkPolicy.secondsPerMinute)
        filter.hideUnavailable = true
        let blocked = try PlanProjectProgress(items: items, preferences: .init(), filter: filter,
            dependencies: [.init(predecessorID: other.id, successorID: item.id)], now: end)
        #expect(blocked.rows.flatMap(\.remaining) == [other] && blocked.weekSeconds == .zero)
        #expect(throws: Problem.self) {
            try PlanProjectProgress(items: items, preferences: .init(hidden: [topic.id]), filter: filter)
        }
    }

    @Test("客户混合来源按当前项目名称合并，客户失效时拒绝扩大范围")
    func customer() throws {
        let folder = OmniCatalog.Folder(id: S.remote, name: S.other, parentID: nil)
        let project = OmniCatalog.Project(id: S.project.id, name: S.topic, folderID: folder.id)
        let catalog = OmniCatalog(folders: [folder], projects: [project], taskIDs: [S.remote],
                                  parents: [:], tags: [], plannedDates: [:], displayOnly: [])
        let current = PlanFacet(id: project.id, path: [folder.name, project.name])
        let linked = PlanItem(title: S.topic, origin: .omniFocus, project: current, remoteID: S.remote)
        let cached = PlanItem(title: S.other, status: .doing, project: S.project)
        let outside = PlanItem(title: S.other, project: S.peer)
        var filter = PlanFilter(focus: start, customer: .init(folderID: folder.id))
        filter.customer?.sources = .all
        let items = [cached, linked, outside]
        let progress = try PlanProjectProgress(items: items, preferences: .init(), filter: filter, catalog: catalog)
        #expect(progress.rows.count == S.one)
        #expect(progress.rows.first?.path == current.fullName)
        #expect(progress.rows.first?.remaining == [cached, linked])
        #expect(throws: Problem.self) {
            try PlanProjectProgress(items: items, preferences: .init(), filter: filter)
        }
    }

    @Test("拒绝跨项目重叠记录与重复任务，禁止用筛选掩盖重复计时")
    func conflicts() throws {
        var first = PlanItem(title: S.topic, project: S.project)
        var other = PlanItem(title: S.other, project: S.peer)
        try first.recordWork(crossing(start))
        try other.recordWork(crossing(start))
        let filter = PlanFilter(focus: start, selected: [S.project.id])
        for items in [[first, first], [first, other]] {
            #expect(throws: Problem.self) {
                try PlanProjectProgress(items: items, preferences: .init(group: .project), filter: filter)
            }
        }
    }
}
