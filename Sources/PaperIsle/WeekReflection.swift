import Foundation
import IsleCore

/// Live, read-only review. A saved weekly inventory has no execution durations
/// and therefore cannot be used as the estimate baseline for this comparison.
struct WeekReflection: Sendable {
    struct Sample: Identifiable, Sendable {
        let id: UUID
        let title: String
        let estimate, actual: Int
        var delta: Int { actual - estimate }
    }

    enum Lens: String, CaseIterable, Sendable {
        case everyday = "日常", study = "学习", work = "工作"

        var nextStep: String {
            switch self {
            case .everyday: "写下下次能直接开始的一步，给休息留出时间。"
            case .study: "下次先闭卷回忆，再做一道练习，把卡住的知识点单独排期。"
            case .work: "写清下一次可交付的结果，单独列出需要他人确认的事项。"
            }
        }
    }

    enum Copy {
        static let title = "智能复盘", all = "全部来源", filtered = " · 已筛选"
        static let future = Problem("所选周尚未开始，开始后可查看实际完成情况。")
        static let definition = "按当前排期重算。计划内完成须排期和完成时间都在该周，超额单列。"
        static let timingNote = "仅比较该周计划内完成、同时有估时和实耗的独立任务。剔除父任务和里程碑，任务累计实耗可能跨周。"
        static let noSamples = "暂无可比时长"
        static let same = "持平"
        static let lineBreak = "\n"
        static let noPlan = "该周没有计划内任务。"
        static let noData = "该周没有计划内任务或可核实的完成记录。"
        static func range(start: Date, last: Date) -> String {
            "\(WeekPolicy.key(start)) 至 \(WeekPolicy.key(last))"
        }
        static func planned(_ finished: Int, _ count: Int) -> String {
            "计划内完成 \(finished)/\(count) 项 · \(PlanStats.rate(finished: finished, total: count))"
        }
        static func completed(_ total: Int, _ matched: Int, _ crossWeek: Int, _ undated: Int, _ extra: Int) -> String {
            "实际完成 \(total) 项 · 计划内 \(matched) · 跨周 \(crossWeek) · 无独立排期 \(undated) · 超额 \(extra)"
        }
        static func outstanding(_ open: Int, _ other: Int, _ unknown: Int) -> String {
            "计划内其余任务 · 仍未完成 \(open) · 其他周完成 \(other) · 完成时间待核实 \(unknown)"
        }
        static func delta(_ value: Int) -> String {
            guard value != .zero else { return same }
            return (value > .zero ? "+" : "−") + PlanTimeModel.formatMinutes(abs(value))
        }
        static func coverage(_ count: Int, _ eligible: Int, _ over: Int) -> String {
            "可比 \(count)/\(eligible) 项 · 超出估时 \(over) 项"
        }
        static func timing(_ estimated: Int, _ actual: Int) -> String {
            "估时 \(PlanTimeModel.formatMinutes(estimated)) · 实耗 \(PlanTimeModel.formatMinutes(actual)) · 偏差 \(delta(actual - estimated))"
        }
        static func open(_ count: Int) -> String {
            "有 \(count) 项仍未完成，先核对剩余步骤，再决定哪些需要顺延。"
        }
        static func unplanned(_ count: Int) -> String {
            "有 \(count) 项完成记录来自超额或无独立排期的任务。检查其中的固定活动，为它们预留时间。"
        }
        static func missed(_ count: Int) -> String {
            "\(count) 项缺少估时或实耗。开始前记估时，结束后补实耗，便于下次对照。"
        }
        static func variance(_ count: Int, _ value: Int) -> String {
            let action = value > .zero ? "下次安排同类任务时多留缓冲。" : "核对是否漏记时间，再调整同类任务的估时。"
            return "\(count) 项合计偏差 \(delta(value))。\(action)"
        }
        static func prompt(_ lens: Lens, _ finished: Int) -> String {
            "\(lens.rawValue)复盘 · 该周完成 \(finished) 项。\(lens.nextStep)"
        }
    }

    let dates, scope: String
    let planned, finished, completed, crossWeek, undated, extra: Int
    let open, completedElsewhere, unknown: Int
    let samples: [Sample]
    let eligible, estimated, actual, over: Int

    var delta: Int { actual - estimated }
    var empty: Bool { planned == .zero && completed == .zero }
    var planSummary: String { planned == .zero ? Copy.noPlan : Copy.planned(finished, planned) }
    var outcomeSummary: String { Copy.completed(completed, finished, crossWeek, undated, extra) }
    var outstandingSummary: String? {
        planned > finished ? Copy.outstanding(open, completedElsewhere, unknown) : nil
    }
    var coverage: String { Copy.coverage(samples.count, eligible, over) }
    var comparison: String { samples.isEmpty ? Copy.noSamples : Copy.timing(estimated, actual) }

    init(items: [PlanItem], preferences: PlanPreferences, filter: PlanFilter,
         catalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [], now: Date) throws {
        try Task.checkCancellation()
        guard filter.scope == .week, items.count <= PlanPolicy.maxItems else { throw PlanPolicy.invalid }
        guard preferences.group != .tag || preferences.hidden.isDisjoint(with: filter.selected) else {
            throw PlanReport.Format.stale
        }
        try PlanPolicy.validateDate(filter.focus)
        try PlanPolicy.validateDate(now)
        guard filter.interval.start <= now else { throw Copy.future }
        let period = try ReportPeriod(unit: .week, focus: filter.focus, now: now)
        guard let last = period.calendar.date(byAdding: .day, value: WeekPolicy.prior, to: period.end) else {
            throw PlanPolicy.invalid
        }
        dates = Copy.range(start: period.start, last: last)
        var ids = Set<UUID>(), remoteIDs = Set<String>(), parents = Set<UUID>()
        for item in items {
            try Task.checkCancellation()
            try item.validate()
            guard ids.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            if let id = item.remoteID, !remoteIDs.insert(id).inserted { throw PlanArchivePolicy.invalidSync }
            if let parent = item.localParentID { parents.insert(parent) }
        }
        try WeekIdentities.validate(items)
        try LocalTaskTree.check(items)
        try catalog?.validate(items: items)
        try PlanDependencyValidator.validate(dependencies, items: items)
        let remoteParents = Set(catalog?.parents.values.map { $0 } ?? [])
        let page = try PlanProjection.make(items: items, preferences: preferences, filter: filter,
                                           catalog: catalog, dependencies: dependencies)
        let restricted = page.workScope.active || filter.customer != nil || !page.selected.isEmpty || filter.hideUnavailable
        scope = (filter.customer?.sources.label ?? filter.source?.label ?? Copy.all) + (restricted ? Copy.filtered : "")
        // Looking at the board alone loses completions scheduled in another week.
        // The current board still owns the denominator, including its availability filter.
        let scoped = try DayRoutineModel.inScopeItems(items, catalog: catalog, preferences: preferences, filter: filter)
        let facts = try ReportFacts(period: period, items: scoped.items)
        let plannedItems = page.rows.filter { $0.status.countsAsWork && !$0.extra }
        let plannedIDs = Set(plannedItems.map(\.reviewIdentity))
        planned = plannedItems.count
        completed = facts.completed.count
        extra = facts.extra
        var matched = Int.zero, outside = Int.zero, withoutDate = Int.zero, candidates = Int.zero
        var pairs = [Sample]()
        for item in facts.completed where !item.extra {
            try Task.checkCancellation()
            guard plannedIDs.contains(item.reviewIdentity) else {
                guard !period.contains(item.planned) else { throw PlanPolicy.invalid }
                if item.planned == nil { withoutDate += 1 } else { outside += 1 }
                continue
            }
            matched += 1
            guard !parents.contains(item.id), item.remoteID.map(remoteParents.contains) != true,
                  !GanttScheduleSpan.isMilestone(item, settings: preferences.effectiveCapacity) else { continue }
            candidates += 1
            guard let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog),
                  let actual = item.actualMinutes else { continue }
            guard PlanCapacitySettings.estimatedRange.contains(estimate) else { throw PlanPolicy.invalid }
            pairs.append(Sample(id: item.reviewIdentity, title: item.title, estimate: estimate, actual: actual))
        }
        finished = matched
        crossWeek = outside
        undated = withoutDate
        open = plannedItems.filter(\.isUnfinished).count
        unknown = plannedItems.filter { $0.status == .done && ($0.completed ?? .distantFuture) > now }.count
        completedElsewhere = planned - finished - open - unknown
        guard completedElsewhere >= .zero, matched == facts.finished else { throw PlanPolicy.invalid }
        eligible = candidates
        samples = pairs.sorted {
            if abs($0.delta) != abs($1.delta) { return abs($0.delta) > abs($1.delta) }
            return $0.id.uuidString < $1.id.uuidString
        }
        estimated = pairs.reduce(.zero) { $0 + $1.estimate }
        actual = pairs.reduce(.zero) { $0 + $1.actual }
        over = pairs.filter { $0.delta > .zero }.count
    }

    func insights(for lens: Lens) -> [String] {
        guard !empty else { return [] }
        var lines = [String]()
        if delta != .zero { lines.append(Copy.variance(samples.count, delta)) }
        if eligible > samples.count { lines.append(Copy.missed(eligible - samples.count)) }
        if open > .zero { lines.append(Copy.open(open)) }
        if extra + undated > .zero { lines.append(Copy.unplanned(extra + undated)) }
        lines.append(Copy.prompt(lens, completed))
        return lines
    }

    /// Clipboard output intentionally contains no task titles, identifiers, tags or notes.
    func summary(for lens: Lens) -> String {
        var lines = [Copy.title, dates, scope, planSummary, outcomeSummary]
        if let outstandingSummary { lines.append(outstandingSummary) }
        lines += [Copy.definition, coverage, comparison, Copy.timingNote]
        lines += insights(for: lens)
        return lines.joined(separator: Copy.lineBreak)
    }
}
