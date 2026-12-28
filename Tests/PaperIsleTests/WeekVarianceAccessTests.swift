import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("周初计划与实际投入的权限、执行身份和去重")
struct WeekVarianceAccessTests {
    private typealias History = WeekBaselineArchive.History
    private typealias Remote = ActionFixture
    private enum Sample {
        static let monday = "2026-12-28"
        static let course = "示例自学系列", practice = "示例章节练习", renamed = "示例章节订正"
        static let project = "示例协作项目", delivery = "示例交付清单", note = "示例独立记录"
        static let firstTag = "例题标签", otherTag = "笔记标签", folder = "sampleFolder"
        static let series = "practiceWeek", occurrence = "practiceWeek.1"
        static let historicalChild = "oldLesson", pendingChild = "oldPractice"
        static let estimate = 20, changed = 45, short = 10, long = 30
        static let one = 1
        static let shortSeconds = short * PlanWorkPolicy.secondsPerMinute
        static let longSeconds = long * PlanWorkPolicy.secondsPerMinute
        static let excess = (long - estimate) * PlanWorkPolicy.secondsPerMinute
    }

    private let first, next: Date
    private var filter: PlanFilter { .init(scope: .week, focus: first) }

    init() throws {
        let day = try WeekPolicy.decode(Sample.monday)
        first = day
        next = try #require(WeekPolicy.shift(day, by: WeekPolicy.next))
    }

    private func capture(_ seed: [PlanItem], catalog: OmniCatalog? = nil) throws -> History {
        let period = try ReportPeriod(unit: .week, focus: first, now: first)
        let base = try WeekBaseline.capture(items: seed, preferences: .init(), catalog: catalog, period: period)
        return History(weeks: [base])
    }

    private func review(_ rows: [PlanItem], history: History, filter: PlanFilter? = nil,
                        preferences: PlanPreferences = .init(), catalog: OmniCatalog? = nil) throws -> WeekReflection {
        try WeekReflection(items: rows, preferences: preferences, filter: filter ?? self.filter,
                           catalog: catalog, now: next, history: history)
    }

    private func completed(_ original: PlanItem, after offset: Int = .zero, seconds: Int) throws -> PlanItem {
        var item = original
        let start = first.addingTimeInterval(TimeInterval(offset))
        let end = start.addingTimeInterval(TimeInterval(seconds))
        try item.recordWork(.init(kind: .manual, spans: [.init(start: start, end: end)]))
        item.status = .done
        item.completed = end
        return item
    }

    @Test("多选标签按并集取一次，项目或工作范围收窄时不带出其他任务的估时、实耗或标题")
    func selectedAndRestricted() throws {
        let tag = try PlanFacet.local(Sample.firstTag)
        let other = try PlanFacet.local(Sample.otherTag)
        let study = try PlanFacet.local(Sample.course)
        let work = try PlanFacet.local(Sample.project)
        let a = PlanItem(title: Sample.practice, planned: first, project: study, tags: [tag, other],
                         note: Sample.note, estimatedMinutes: Sample.estimate)
        let b = PlanItem(title: Sample.delivery, planned: first, project: work, estimatedMinutes: Sample.changed)
        let history = try capture([a, b])
        var saved = try completed(a, seconds: Sample.longSeconds)
        saved.title = Sample.renamed
        saved.estimatedMinutes = Sample.changed
        let hidden = try completed(b, after: Sample.longSeconds, seconds: Sample.shortSeconds)
        let rows = [hidden, saved]
        var tags = filter, projects = filter
        tags.selected = [tag.id, other.id]
        projects.selected = [study.id]
        var restricted = PlanPreferences()
        restricted.workScope.excludedProjects = [work.id]
        for report in try [
            review(rows, history: history, filter: tags),
            review(rows, history: history, filter: projects, preferences: .init(group: .project)),
            review(rows, history: history, preferences: restricted)
        ] {
            let result = report.analysis
            #expect(result.planned == Sample.one && result.finished == Sample.one)
            #expect(result.rows.map(\.id) == [saved.reviewIdentity])
            #expect(result.rows.first?.title == saved.title && result.rows.first?.canOpen == true)
            #expect(result.rows.first?.matches(saved) == true && result.rows.first?.matches(hidden) == false)
            #expect(result.estimates.map(\.id) == [saved.reviewIdentity])
            #expect(result.projects.map(\.id) == [study.id])
            #expect(result.trend.last?.minutes == Sample.estimate && result.trend.last?.seconds == Sample.longSeconds)
            #expect(result.minutes == Sample.estimate && result.seconds == Sample.longSeconds)
            #expect(result.overSeconds == Sample.excess && result.underSeconds == .zero)
            #expect(result.comparable == Sample.one && result.added == .zero && result.removed == .zero)
            let text = [result.summary] + WeekReflection.Lens.allCases.map { report.summary(for: $0) }
            for token in [a.title, saved.title, hidden.title, saved.note, tag.name, study.name,
                          saved.reviewIdentity.uuidString, hidden.reviewIdentity.uuidString] {
                #expect(!text.contains { $0.contains(token) })
            }
        }
        #expect(throws: (any Error).self) {
            try review(rows, history: history, filter: tags, preferences: .init(hidden: [tag.id]))
        }
    }

    @Test("切换来源、外部任务失联或清除后，旧基线不恢复外部时长或判成移出")
    func revokedRemote() throws {
        let local = PlanItem(title: Sample.practice, planned: first, estimatedMinutes: Sample.estimate)
        var external = Remote.item(Sample.series)
        external.planned = first
        external.estimatedMinutes = Sample.changed
        let catalog = Remote.catalog([external])
        let history = try capture([local, external], catalog: catalog)
        let live = try completed(local, seconds: Sample.shortSeconds)
        let remote = try completed(external, after: Sample.shortSeconds, seconds: Sample.longSeconds)
        var lost = remote
        lost.missing = true
        var onlyLocal = filter
        onlyLocal.source = .local
        for report in try [
            review([live, remote], history: history, filter: onlyLocal, catalog: catalog),
            review([live, lost], history: history, catalog: Remote.catalog([])),
            review([live], history: history)
        ] {
            let result = report.analysis
            #expect(result.planned == Sample.one && result.finished == Sample.one)
            #expect(result.rows.map(\.id) == [local.id] && result.estimates.map(\.id) == [local.id])
            #expect(result.seconds == Sample.shortSeconds && result.minutes == Sample.estimate)
            #expect(result.removed == .zero && result.cancelled == .zero)
            #expect(!result.summary.contains(remote.title))
        }
        var unavailable = PlanPreferences()
        unavailable.workScope.includedFolders = [Sample.folder]
        #expect(throws: (any Error).self) { try review([live], history: history, preferences: unavailable) }
    }

    @Test("重复任务推进后按执行标识匹配原估时，历史卡只读，新实例不继承工时")
    func advancedOccurrence() throws {
        var source = Remote.item(Sample.series)
        source.planned = first
        var before = Remote.catalog([source])
        before.taskMeta?[Sample.series] = .init(estimatedMinutes: Sample.estimate)
        before.completionStates?[Sample.series] = .init(repeating: true, past: false, modified: nil)
        let history = try capture([source], catalog: before)
        var active = source
        active.reviewID = UUID()
        active.planned = next
        var past = Remote.item(Sample.occurrence)
        past.reviewID = source.reviewIdentity
        past.planned = first
        past.title = source.title
        let done = try completed(past, seconds: Sample.longSeconds)
        let items = [active, done]
        var catalog = Remote.catalog(items)
        catalog.completionStates?[Sample.series] = .init(repeating: true, past: false, modified: nil)
        catalog.completionStates?[Sample.occurrence] = .init(repeating: false, past: true, modified: nil)
        catalog.taskMeta?[Sample.series] = .init(estimatedMinutes: Sample.changed)
        catalog.taskMeta?[Sample.occurrence] = .init(estimatedMinutes: Sample.short)
        let result = try review(items, history: history, catalog: catalog).analysis
        #expect(result.planned == Sample.one && result.finished == Sample.one)
        #expect(result.minutes == Sample.estimate && result.seconds == Sample.longSeconds)
        #expect(result.comparable == Sample.one && result.overSeconds == Sample.excess)
        #expect(result.added == .zero && result.removed == .zero)
        #expect(result.rows.map(\.id) == [source.reviewIdentity])
        #expect(result.estimates.map(\.id) == [source.reviewIdentity])
        #expect(result.rows.first?.canOpen == false && result.estimates.first?.canOpen == false)
        #expect(result.rows.first?.taskID == done.id)
        #expect(result.rows.first?.matches(done) == false && result.rows.first?.matches(active) == false)
        var duplicate = active
        duplicate.reviewID = done.reviewIdentity
        #expect(throws: (any Error).self) { try review([duplicate, done], history: history, catalog: catalog) }
    }

    @Test("关闭扩展保留普通副本，历史子项只读且不抵消当前排期")
    func offlineHistory() throws {
        var live = Remote.item(Sample.series)
        live.planned = first
        var past = Remote.item(Sample.occurrence)
        past.planned = first
        var old = Remote.item(Sample.historicalChild)
        old.planned = first
        let completedChild = try completed(old, seconds: Sample.shortSeconds)
        var pending = Remote.item(Sample.pendingChild)
        pending.planned = first
        let items = [live, past, completedChild, pending]
        var catalog = Remote.catalog(items, parents: [
            Sample.occurrence: Sample.series, Sample.historicalChild: Sample.occurrence,
            Sample.pendingChild: Sample.occurrence
        ])
        catalog.completionStates?[Sample.occurrence] = .init(repeating: false, past: true, modified: nil)
        catalog.taskMeta?[Sample.series] = .init(estimatedMinutes: Sample.changed)
        let period = try ReportPeriod(unit: .week, focus: first, now: first)
        let base = try WeekBaseline.capture(items: items, preferences: .init(), catalog: nil,
                                            period: period, constraintCatalog: catalog)
        #expect(Set(base.entries.map(\.id)) == [live.id, completedChild.id])
        let entry = try #require(base.entries.first { $0.id == live.id })
        #expect(!entry.container && entry.estimate == nil)
        let value = try WeekReflection(items: items, preferences: .init(), filter: filter, now: next,
                                       history: .init(weeks: [base]), constraintCatalog: catalog)
        let result = value.analysis
        #expect(Set(result.rows.map(\.id)) == [live.id, completedChild.id])
        #expect(result.rows.first { $0.id == completedChild.id }?.canOpen == false)
        #expect(result.rows.first { $0.id == live.id }?.canOpen == true)
        #expect(result.seconds == Sample.shortSeconds && result.minutes == .zero)
        var project = try #require(catalog.projects.first)
        project.status = .dropped
        let dropped = OmniCatalog(folders: [], projects: [project], taskIDs: catalog.taskIDs, parents: catalog.parents,
                                  tags: catalog.tags, plannedDates: catalog.plannedDates, displayOnly: catalog.displayOnly,
                                  completionStates: catalog.completionStates, taskMeta: catalog.taskMeta, tagMeta: catalog.tagMeta)
        let excluded = try WeekReflection(items: items, preferences: .init(), filter: filter, now: next,
                                          history: .init(weeks: [base]), constraintCatalog: dropped)
        #expect(excluded.analysis.rows.isEmpty && excluded.analysis.seconds == .zero)
    }

    @Test("父子各自记录的相邻时段只入账一次，子任务标签不能带出父任务投入")
    func ownEffort() throws {
        let label = try PlanFacet.local(Sample.firstTag)
        let parent = PlanItem(title: Sample.course, planned: first, estimatedMinutes: Sample.changed)
        let child = PlanItem(title: Sample.practice, planned: first, tags: [label],
                             localParentID: parent.id, estimatedMinutes: Sample.estimate)
        let history = try capture([parent, child])
        let a = try completed(parent, after: Sample.longSeconds, seconds: Sample.shortSeconds)
        let b = try completed(child, seconds: Sample.longSeconds)
        let all = try review([b, a], history: history).analysis
        #expect(all.seconds == Sample.shortSeconds + Sample.longSeconds)
        #expect(all.minutes == Sample.estimate && all.comparable == Sample.one)
        #expect(all.estimates.map(\.id) == [child.id])
        var tagged = filter
        tagged.selected = [label.id]
        let one = try review([a, b], history: history, filter: tagged).analysis
        #expect(one.rows.map(\.id) == [child.id])
        #expect(one.seconds == Sample.longSeconds && one.minutes == Sample.estimate)
        #expect(one.comparable == Sample.one && one.overSeconds == Sample.excess)
        var replay = a
        replay.workLog = b.workLog
        replay.actualMinutes = b.actualMinutes
        #expect(throws: (any Error).self) { try review([b, replay], history: history, filter: tagged) }
    }

    @Test("本周取消、已删除、仍可见但移到下周分别处理，其他周记录不能替代本周基线")
    func unavailableAndCancelled() throws {
        let current = PlanItem(title: Sample.course, planned: first, estimatedMinutes: Sample.estimate)
        let cancelled = PlanItem(title: Sample.practice, planned: first, estimatedMinutes: Sample.changed)
        let deleted = PlanItem(title: Sample.delivery, planned: first, estimatedMinutes: Sample.changed)
        let history = try capture([current, cancelled, deleted])
        var moved = current
        moved.planned = next
        var removed = try completed(cancelled, seconds: Sample.shortSeconds)
        removed.status = .cancelled
        removed.completed = nil
        let result = try review([moved, removed], history: history).analysis
        #expect(result.planned == Sample.one && result.finished == .zero)
        #expect(result.cancelled == Sample.one && result.removed == Sample.one)
        #expect(result.rows.map(\.id) == [moved.id] && result.estimates.isEmpty)
        #expect(result.minutes == Sample.estimate && result.seconds == .zero)
        let previous = try #require(WeekPolicy.shift(first, by: WeekPolicy.prior))
        var old = current
        old.planned = previous
        old.estimatedMinutes = Sample.changed
        let earlier = try review([old], history: history, filter: .init(focus: previous)).analysis
        #expect(!earlier.hasBaseline)
        #expect(earlier.planned == Sample.one && earlier.minutes == Sample.changed)
        #expect(earlier.removed == .zero && earlier.cancelled == .zero)
        #expect(earlier.rows.map(\.id) == [old.id])
    }

    @Test("同一标识换成其他来源后不继承旧估时，旧详情无法打开新任务")
    func changedSource() throws {
        let local = PlanItem(title: Sample.practice, planned: first, estimatedMinutes: Sample.estimate)
        let history = try capture([local])
        let priorReport = try review([local], history: history)
        let previous = try #require(priorReport.analysis.rows.first)
        let replacement = PlanItem(id: local.id, title: local.title, origin: .markdown, planned: first,
                                   key: .init(library: UUID(), document: UUID()),
                                   markdown: .init(line: Sample.one, text: Sample.note, heading: nil),
                                   estimatedMinutes: Sample.changed)
        let live = try completed(replacement, seconds: Sample.shortSeconds)
        let result = try review([live], history: history).analysis
        #expect(!previous.matches(live))
        #expect(result.planned == .zero && result.added == Sample.one)
        #expect(result.minutes == .zero && result.seconds == Sample.shortSeconds)
        #expect(result.estimates.first?.estimatedAtCapture == false)
        #expect(result.estimates.first?.estimate == Sample.changed)
        #expect(result.trend.last?.minutes == nil)
    }

    @Test("复盘时钟早于本周基线或同周记录重复时阻止计算")
    func invalidHistory() throws {
        let task = PlanItem(title: Sample.practice, planned: first, estimatedMinutes: Sample.estimate)
        let later = first.addingTimeInterval(TimeInterval(Sample.shortSeconds))
        let period = try ReportPeriod(unit: .week, focus: first, now: later)
        let base = try WeekBaseline.capture(items: [task], preferences: .init(), catalog: nil, period: period)
        #expect(throws: (any Error).self) {
            try WeekReflection(items: [task], preferences: .init(), filter: filter, now: first,
                               history: History(weeks: [base]))
        }
        #expect(throws: (any Error).self) {
            try review([task], history: History(weeks: [base, base]))
        }
    }
}
