import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("本周进展仅限本机当前范围，计划与用时独立")
struct WeekReflectionProgressTests {
    private enum Sample {
        static let monday = "2026-12-28"
        static let task = "示例练习", summary = "已整理示例一", next = "继续示例二"
        static let project = "阅读项目", hidden = "其他项目", remote = "sampleTask"
        static let first = "较早的记录", later = "较晚的记录"
        static let part = 15, count = 2
        static let seconds = part * PlanWorkPolicy.secondsPerMinute
        static let interval = TimeInterval(seconds)
        static let clock = PlanCapacitySettings().workdayStart
    }

    private let start: Date
    private let next: Date
    private var filter: PlanFilter { .init(scope: .week, focus: start) }

    init() throws {
        let monday = try WeekPolicy.decode(Sample.monday)
        start = monday
        next = try #require(WeekPolicy.shift(monday, by: WeekPolicy.next))
    }

    private func adding(_ item: PlanItem, at date: Date, text: String = Sample.summary,
                        work: PlanWorkSession? = nil) throws -> PlanItem {
        try PlanProgressRequest(item: item, version: UUID())
            .applying(summary: text, next: Sample.next, session: work, editing: nil, now: date)
    }

    @Test("未排期任务只记文字时仅显示已发生的进展，不改变投入、安排、完成或复制内容")
    func textOnly() throws {
        let initial = PlanItem(title: Sample.task)
        let current = start.addingTimeInterval(Sample.interval)
        let first = try adding(initial, at: start, text: Sample.first)
        let latest = try adding(first, at: current)
        let item = try adding(latest, at: next, text: Sample.later)
        let report = try WeekReflection(items: [item], preferences: .init(), filter: filter, now: current)
        let old = try WeekReflection(items: [initial], preferences: .init(), filter: filter, now: current)
        #expect(report.analysis.progress.map(\.id) == [item.reviewIdentity])
        #expect(report.analysis.progress.first?.entries.map(\.summary) == [Sample.summary, Sample.first])
        #expect(report.analysis.progress.first?.entries.first?.next == Sample.next)
        #expect(report.analysis.rows.isEmpty && report.analysis.seconds == .zero)
        #expect(report.planned == .zero && report.completed == .zero)
        #expect(report.analysis.summary == old.analysis.summary)
        for lens in WeekReflection.Lens.allCases {
            #expect(report.summary(for: lens) == old.summary(for: lens))
        }
    }

    @Test("跨周投入按时段切分，文字仅归结束前最后一刻，分段和估时不变",
          arguments: [false, true])
    func boundary(endsAtMidnight: Bool) throws {
        var task = PlanItem(title: Sample.task, estimatedMinutes: Sample.part * Sample.count)
        try task.setScheduleParts([start, next].map {
            .init(day: $0, clock: Sample.clock, minutes: Sample.part)
        })
        let end = endsAtMidnight ? next : next.addingTimeInterval(Sample.interval)
        let work = PlanWorkSession(kind: .manual, spans: [
            .init(start: next.addingTimeInterval(-Sample.interval), end: end)
        ])
        let updated = try adding(task, at: end, work: work)
        let first = try WeekReflection(items: [updated], preferences: .init(), filter: filter, now: end)
        let following = try WeekReflection(items: [updated], preferences: .init(),
                                           filter: .init(scope: .week, focus: next), now: end)
        #expect(updated.scheduleParts == task.scheduleParts)
        #expect(first.analysis.seconds == Sample.seconds)
        #expect(following.analysis.seconds == (endsAtMidnight ? .zero : Sample.seconds))
        #expect(first.analysis.minutes == Sample.part && following.analysis.minutes == Sample.part)
        #expect(first.analysis.progress.isEmpty == !endsAtMidnight)
        #expect(following.analysis.progress.isEmpty == endsAtMidnight)
        let groups = first.analysis.progress + following.analysis.progress
        #expect(groups.flatMap(\.entries).map(\.id) == updated.progressLog?.entries.map(\.id))
        for report in [first, following] {
            #expect(!report.analysis.summary.contains(Sample.summary))
            #expect(!report.analysis.summary.contains(Sample.next))
        }
    }

    @Test("同名任务依执行标识独立展示，项目筛选与工作范围都不能被进展绕过")
    func restricted() throws {
        let allowed = try PlanFacet.local(Sample.project)
        let excluded = try PlanFacet.local(Sample.hidden)
        let visible = try adding(PlanItem(title: Sample.task, project: allowed), at: start)
        let hidden = try adding(PlanItem(title: Sample.task, project: excluded),
                                at: start.addingTimeInterval(Sample.interval))
        let items = [visible, hidden]
        var preferences = PlanPreferences(group: .project)
        let report = try WeekReflection(items: items, preferences: preferences, filter: filter, now: next)
        #expect(report.analysis.progress.map(\.id) == [hidden.id, visible.id])
        var selected = filter
        selected.selected = [allowed.id]
        let filtered = try WeekReflection(items: items, preferences: preferences, filter: selected, now: next)
        #expect(filtered.analysis.progress.map(\.id) == [visible.id])
        preferences.workScope.excludedProjects = [excluded.id]
        let scoped = try WeekReflection(items: items, preferences: preferences, filter: filter, now: next)
        #expect(scoped.analysis.progress.map(\.id) == [visible.id])
    }

    @Test("关闭外部扩展后仅用于核对限制的旧目录不可授予进展查看权限")
    func offline() throws {
        let item = try adding(ActionFixture.item(Sample.remote), at: start)
        let catalog = ActionFixture.catalog([item])
        let live = try WeekReflection(items: [item], preferences: .init(), filter: filter,
                                      catalog: catalog, now: next)
        let restricted = try WeekReflection(items: [item], preferences: .init(), filter: filter,
                                            now: next, constraintCatalog: catalog)
        #expect(live.analysis.progress.map(\.id) == [item.id])
        #expect(restricted.analysis.progress.isEmpty)
    }
}
