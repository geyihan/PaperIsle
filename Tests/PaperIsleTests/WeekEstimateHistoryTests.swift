import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("复盘估时的样本范围和草稿保护")
struct WeekEstimateHistoryTests {
    private typealias F = ActionFixture
    private typealias History = WeekEstimateHistory

    private enum Sample {
        static let title = "Swift 练习", normalized = "SWIFT 练习"
        static let series = "practice", unrelated = "reading"
        static let estimate = 20, actual = 30, half = 10
        static let slots = 1...3, extra = 4, other = 5, future = -1
        static let line = 1
        static let day = PlanPolicy.calendar.startOfDay(for: F.now)
        static let clock = PlanCapacitySettings().workdayStart
        static var target: PlanItem {
            PlanItem(title: normalized, project: F.facet, estimatedMinutes: estimate)
        }
        static func done(_ slot: Int, legacy: Int? = nil) throws -> PlanItem {
            let end = F.now.addingTimeInterval(-TimeInterval(slot * PlanClock.minutesPerHour * PlanWorkPolicy.secondsPerMinute))
            let prior = try #require(PlanPolicy.calendar.date(byAdding: .weekOfYear, value: WeekPolicy.prior, to: end))
            let first = prior.addingTimeInterval(-TimeInterval(half * PlanWorkPolicy.secondsPerMinute))
            let start = end.addingTimeInterval(-TimeInterval((actual - half) * PlanWorkPolicy.secondsPerMinute))
            var row = PlanItem(title: title, status: .done, completed: end, project: F.facet,
                               estimatedMinutes: estimate, actualMinutes: legacy)
            try row.recordWork(.init(kind: .manual, spans: [.init(start: first, end: prior), .init(start: start, end: end)]))
            return row
        }
        static func markdown(_ item: PlanItem, library: UUID) -> PlanItem {
            var row = item
            row.origin = .markdown
            row.key = .init(library: library, document: UUID())
            row.markdown = .init(line: line, text: row.title, heading: nil)
            return row
        }
        static func plan(_ rows: [PlanItem], at date: Date, estimate: Int?, origin: PlanOrigin? = nil) throws -> WeekBaseline {
            let period = try ReportPeriod(unit: .week, focus: date, now: date)
            return WeekBaseline(week: WeekPolicy.key(period.start), capturedAt: date,
                                zone: period.calendar.timeZone.identifier, entries: rows.map {
                .init(id: $0.reviewIdentity, origin: origin ?? $0.origin, estimate: estimate,
                      day: .zero, clock: nil, parts: [], container: false, milestone: false)
            })
        }
    }

    @Test("同项目同名任务按执行计一次，跨周时段与分段排期不增加样本，排除其他项目和过期快照")
    func local() throws {
        let target = Sample.target
        var rows = try Sample.slots.map { try Sample.done($0) }
        try rows[rows.startIndex].setScheduleParts([
            .init(day: Sample.day, clock: Sample.clock, minutes: Sample.half),
            .init(day: Sample.day, clock: PlanCapacitySettings().workdayEnd, minutes: Sample.half)
        ])
        var other = try Sample.done(Sample.extra)
        other.project = F.wait
        let history = try History(items: rows + [target, other], catalog: nil, before: F.now)
        let result = try #require(try history.forecast(for: target))
        #expect(result.sampleCount == Sample.slots.count && result.medianMinutes == Sample.actual)
        #expect(result.suggestedMinutes == Sample.actual)
        var changed = target
        changed.title = Sample.title
        #expect(try history.forecast(for: changed) == nil)
        #expect(try history.forecast(for: Sample.target) == nil)
        changed.project = nil
        #expect(!History.canOffer(changed))
    }

    @Test("周复盘和详情采用同一条最早估时，后续改估与重新排期不覆盖未估时状态")
    func firstObservation() throws {
        let target = Sample.target
        let rows = try Sample.slots.map { try Sample.done($0) }
        let prior = try #require(PlanPolicy.calendar.date(byAdding: .weekOfYear, value: WeekPolicy.prior, to: F.now))
        let latest = try Sample.plan(rows, at: F.now, estimate: Sample.estimate)
        let first = try Sample.plan(rows, at: prior, estimate: PlanClock.minutesPerHour)
        let unknown = try Sample.plan(rows, at: prior, estimate: nil)
        let items = rows + [target]
        func compare(_ earliest: WeekBaseline) throws -> WeekForecast.Result? {
            let saved = WeekBaselineArchive.History(weeks: [earliest, latest])
            let review = try History(items: items, catalog: nil, before: F.now, history: saved)
            let forecast = try review.forecast(for: target)
            let hint = try History.suggestion(for: target, items: items, preferences: .init(), filter: .init(),
                                              catalog: nil, dependencies: [], before: F.now, history: saved)
            #expect(hint == forecast)
            return hint
        }
        #expect(try compare(first)?.underCount == rows.count)
        #expect(try compare(unknown) == nil)
        #expect(throws: Problem.self) { try compare(latest) }
    }

    @Test("跨来源同标识、截止后采集和范围外的基线均不改变可见同组样本")
    func baselineScope() throws {
        let target = Sample.target
        let rows = try Sample.slots.map { try Sample.done($0) }
        let later = try #require(PlanPolicy.calendar.date(byAdding: .weekOfYear, value: WeekPolicy.next, to: F.now))
        let other = try Sample.plan(rows, at: F.now, estimate: nil, origin: .markdown)
        let future = try Sample.plan(rows, at: later, estimate: nil)
        let saved = WeekBaselineArchive.History(weeks: [other, future])
        let items = rows + [target]
        let review = try History(items: items, catalog: nil, before: F.now, history: saved)
        #expect(try review.forecast(for: target)?.suggestedMinutes == Sample.actual)
        let excluded = try History.suggestion(for: target, items: items, preferences: .init(), filter: .init(source: .markdown),
                                              catalog: nil, dependencies: [], before: F.now, history: saved)
        #expect(excluded == nil)
    }

    @Test("Markdown 任务按知识库隔离，同名本机任务不拼成第三条")
    func markdown() throws {
        let library = UUID()
        let target = Sample.markdown(Sample.target, library: library)
        let rows = try Sample.slots.map { try Sample.done($0) }
        let same = rows.map { Sample.markdown($0, library: library) }
        let other = Sample.markdown(try Sample.done(Sample.extra), library: UUID())
        let scoped = [target, other] + Array(same.dropLast())
        let mixed = try History(items: scoped + [Sample.done(Sample.other)], catalog: nil, before: F.now)
        #expect(try mixed.forecast(for: target) == nil)
        let complete = try History(items: same + [target, other], catalog: nil, before: F.now)
        #expect(try complete.forecast(for: target)?.sampleCount == Sample.slots.count)
    }

    @Test("历史累计、未来完成、截止后补录、父项、里程碑、无估时和重复记录不构成第三次有效执行")
    func incomplete() throws {
        let target = Sample.target
        let rows = try Sample.slots.dropLast().map { try Sample.done($0) } + [target]
        var old = try Sample.done(Sample.extra)
        old.workLog = nil
        var future = try Sample.done(Sample.extra)
        future.completed = F.now
        var late = try Sample.done(Sample.future)
        late.completed = old.completed
        var milestone = try Sample.done(Sample.extra)
        milestone.milestone = true
        var missing = try Sample.done(Sample.extra)
        missing.estimatedMinutes = nil
        let parent = try Sample.done(Sample.extra)
        let mixed = try Sample.done(Sample.extra, legacy: Sample.estimate)
        for candidate in [old, future, late, milestone, missing, parent, mixed] {
            let history = try History(items: rows + [candidate], catalog: nil, before: F.now, localParents: [parent.id])
            #expect(try history.forecast(for: target) == nil)
        }
        #expect(throws: Problem.self) { try History(items: rows + [target], catalog: nil, before: F.now) }
        #expect(throws: Problem.self) { try History(items: rows + [parent, parent], catalog: nil, before: F.now) }
    }

    @Test("OmniFocus 历史实例跟随系列标识，关闭扩展、放弃项目或同名不同系列时不推荐")
    func recurring() throws {
        var target = F.item(Sample.series)
        target.reviewID = UUID()
        let rows = try Sample.slots.map { slot -> PlanItem in
            var row = try Sample.done(slot)
            row.origin = .omniFocus
            row.remoteID = "\(Sample.series).\(slot)"
            row.reviewID = slot == Sample.slots.lowerBound ? target.id : row.id
            return row
        }
        var other = F.item(Sample.unrelated)
        other.title = target.title
        let items = [target, other] + rows
        try WeekIdentities.validate(items)
        let base = F.catalog(items)
        let history = try History(items: items, catalog: base, before: F.now)
        #expect(try history.forecast(for: target)?.sampleCount == rows.count)
        #expect(try history.forecast(for: other) == nil)
        #expect(try History(items: items, catalog: nil, before: F.now).forecast(for: target) == nil)
        var project = try #require(base.projects.first)
        project.status = .dropped
        let closed = OmniCatalog(folders: [], projects: [project], taskIDs: base.taskIDs, parents: [:],
                                 tags: base.tags, plannedDates: base.plannedDates, displayOnly: base.displayOnly,
                                 completionStates: base.completionStates, taskMeta: base.taskMeta, tagMeta: base.tagMeta)
        #expect(try History(items: items, catalog: closed, before: F.now).forecast(for: target) == nil)
    }

    @Test("详情遵循当前来源、标签与项目权限")
    func inspectorSelection() throws {
        var target = Sample.target
        target.tags = [F.wait]
        let items = try Sample.slots.map { try Sample.done($0) } + [target]
        func suggest(_ filter: PlanFilter, preferences: PlanPreferences = .init()) throws -> Int? {
            try History.suggestion(for: target, items: items, preferences: preferences, filter: filter,
                                   catalog: nil, dependencies: [], before: F.now)?.suggestedMinutes
        }
        #expect(try suggest(.init(source: .local)) == Sample.actual)
        #expect(try suggest(.init(source: .markdown)) == nil)
        #expect(try suggest(.init(selected: [F.wait.id])) == nil)
        #expect(throws: Problem.self) { try suggest(.init(customer: .init(folderID: F.facet.id))) }
        var preferences = PlanPreferences()
        preferences.hidden = [F.wait.id]
        #expect(throws: Problem.self) { try suggest(.init(selected: [F.wait.id]), preferences: preferences) }
        preferences.hidden.removeAll()
        preferences.workScope = .init(excludedProjects: [F.facet.id])
        #expect(try suggest(.init(), preferences: preferences) == nil)
    }

    @MainActor @Test("采纳只抬高未编辑的本地草稿，保留冲突检查，固定、分段、已完成及外部任务不可采纳")
    func draft() throws {
        var task = Sample.target
        task.planned = Sample.day
        task.plannedClock = Sample.clock
        let version = UUID()
        let draft = PlanTaskInspectorDraft(task, version: version)
        draft.adoptEstimate(Sample.half)
        #expect(!draft.dirty)
        draft.adoptEstimate(Sample.actual)
        #expect(draft.dirty && draft.original == task)
        draft.adoptEstimate(PlanCapacitySettings.estimatedRange.upperBound)
        let check = InspectorTimeChange(original: task, proposed: draft.form.item, version: version,
                                        omniEnabled: false, settings: .init())
        #expect(check?.minutes == Sample.actual)
        var pinned = task
        pinned.schedulePinned = true
        try task.setScheduleParts([.init(day: Sample.day, clock: Sample.clock, minutes: Sample.estimate)])
        let finished = try Sample.done(Sample.extra)
        for row in [task, pinned, finished, F.item(Sample.series)] {
            let locked = PlanTaskInspectorDraft(row, version: version)
            locked.adoptEstimate(Sample.actual)
            #expect(!locked.dirty)
        }
    }
}
