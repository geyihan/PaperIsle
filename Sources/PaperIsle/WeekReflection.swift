import Foundation
import IsleCore

extension PlanProgressPolicy {
    static let reservationReview = "时段核对"
}

extension PlanProgress {
    /// A skipped block uses the non-execution field in storage. It is a
    /// historical decision, never an instruction for the next session.
    var reviewLabel: String? { reviewedPart == nil ? nil : PlanProgressPolicy.reservationReview }
}

/// Local disclosure only. No scheduling fields, durations, task links or
/// full logs travel with this projection or enter the clipboard summaries.
struct WeekReflectionProgress: Identifiable, Sendable {
    struct Entry: Identifiable, Sendable {
        let id: UUID
        let date: Date
        let summary, next: String
        let reviewLabel: String?
    }

    let id: UUID
    let title: String
    let entries: [Entry]

    init?(item: PlanItem, period: ReportPeriod) {
        guard let log = item.progressLog else { return nil }
        // Progress is owned by its own instant, never by each week touched
        // by its work session or by a task's multiple reservations.
        let visible = log.entries.reversed().compactMap { entry -> Entry? in
            guard period.contains(entry.date), entry.date <= period.now else { return nil }
            return Entry(id: entry.id, date: entry.date, summary: entry.summary, next: entry.next,
                         reviewLabel: entry.reviewLabel)
        }
        guard !visible.isEmpty else { return nil }
        id = item.reviewIdentity
        title = item.title
        entries = visible
    }

    static func recentFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        let a = lhs.entries.first?.date ?? .distantPast
        let b = rhs.entries.first?.date ?? .distantPast
        return a == b ? lhs.id.uuidString < rhs.id.uuidString : a > b
    }
}

/// The live inventory remains distinct from both the first observed plan
/// and the user's editable weekly review. Neither snapshot owns work logs.
struct WeekReflection: Sendable {
    struct Sample: Identifiable, Sendable {
        let id: UUID
        let title: String
        let estimate, actualSeconds: Int
        var deltaSeconds: Int { actualSeconds - estimate * PlanWorkPolicy.secondsPerMinute }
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
        static let definition = "按当前排期重算。该周有排期且在该周完成，计入计划内完成。多段只计一项，超额单列。"
        static let effortNote = "按记录时段归周，含未完成和未排期任务。无日期的旧用时只计入任务累计。"
        static let timingNote = "仅比较该周计划内完成、同时有估时和实耗的独立任务。剔除父任务和里程碑，任务累计实耗可能跨周。"
        static let noSamples = "暂无可比时长"
        static let same = "持平"
        static let lineBreak = "\n"
        static let noPlan = "该周没有计划内任务。"
        static let noData = "该周没有计划内任务、完成或用时记录。"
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
        static func effort(seconds: Int, count: Int) -> String {
            count == .zero ? "该周实际投入 · 未记录" : "该周实际投入 \(PlanWorkFormat.duration(seconds)) · \(count) 项"
        }
        static func delta(seconds value: Int) -> String {
            guard value != .zero else { return same }
            return (value > .zero ? "+" : "−") + PlanWorkFormat.duration(abs(value))
        }
        static func coverage(_ count: Int, _ eligible: Int, _ over: Int) -> String {
            "可比 \(count)/\(eligible) 项 · 超出估时 \(over) 项"
        }
        static func timing(_ estimated: Int, actualSeconds: Int) -> String {
            let gap = actualSeconds - estimated * PlanWorkPolicy.secondsPerMinute
            return "估时 \(PlanTimeModel.formatMinutes(estimated)) · 累计实耗 \(PlanWorkFormat.duration(actualSeconds)) · 偏差 \(delta(seconds: gap))"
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
        static func variance(_ count: Int, seconds value: Int) -> String {
            let action = value > .zero ? "下次安排同类任务时多留缓冲。" : "核对是否漏记时间，再调整同类任务的估时。"
            return "\(count) 项合计偏差 \(delta(seconds: value))。\(action)"
        }
        static func prompt(_ lens: Lens, _ finished: Int) -> String {
            "\(lens.rawValue)复盘 · 该周完成 \(finished) 项。\(lens.nextStep)"
        }
    }

    let dates, scope: String
    let planned, finished, completed, crossWeek, undated, extra: Int
    let open, completedElsewhere, unknown: Int
    let samples: [Sample]
    let eligible, estimated, actualSeconds, over: Int
    let effortSeconds, effortCount: Int
    let analysis: WeekVariance

    var actual: Int { actualSeconds / PlanWorkPolicy.secondsPerMinute }
    var delta: Int { actual - estimated }
    var deltaSeconds: Int { actualSeconds - estimated * PlanWorkPolicy.secondsPerMinute }
    var empty: Bool { analysis.empty && planned == .zero && completed == .zero && effortSeconds == .zero }
    var effortSummary: String { Copy.effort(seconds: effortSeconds, count: effortCount) }
    var planSummary: String { planned == .zero ? Copy.noPlan : Copy.planned(finished, planned) }
    var outcomeSummary: String { Copy.completed(completed, finished, crossWeek, undated, extra) }
    var outstandingSummary: String? {
        planned > finished ? Copy.outstanding(open, completedElsewhere, unknown) : nil
    }
    var coverage: String { Copy.coverage(samples.count, eligible, over) }
    var comparison: String { samples.isEmpty ? Copy.noSamples : Copy.timing(estimated, actualSeconds: actualSeconds) }

    init(items: [PlanItem], preferences: PlanPreferences, filter: PlanFilter,
         catalog: OmniCatalog? = nil, dependencies: [PlanDependency] = [], now: Date,
         history: WeekBaselineArchive.History = .init(), constraintCatalog: OmniCatalog? = nil) throws {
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
        try PlanWorkLog.validate(items)
        try LocalTaskTree.check(items)
        let constraints = catalog ?? constraintCatalog
        try constraints?.validate(items: items)
        try PlanDependencyValidator.validate(dependencies, items: items)
        let remoteParents = Set(constraints?.parents.values.map { $0 } ?? [])
        let groups = WeekBaseline.Groups(items: items, catalog: constraints)
        let page = try PlanProjection.make(items: items, preferences: preferences, filter: filter,
                                           catalog: catalog, dependencies: dependencies)
        let restricted = page.workScope.active || filter.customer != nil || !page.selected.isEmpty || filter.hideUnavailable
        scope = (filter.customer?.sources.label ?? filter.source?.label ?? Copy.all) + (restricted ? Copy.filtered : "")
        // Looking at the board alone loses completions scheduled in another week.
        // The current board still owns the denominator, including its availability filter.
        let scoped = try DayRoutineModel.inScopeItems(items, catalog: catalog, preferences: preferences, filter: filter)
        analysis = try WeekVariance(scoped: scoped.items, schedules: scoped.schedules,
                                    groups: groups,
                                    preferences: preferences, filter: filter,
                                    page: page, parents: parents, remoteParents: remoteParents, catalog: catalog,
                                    period: period, history: history)
        effortSeconds = analysis.seconds
        effortCount = analysis.recorded
        let facts = try ReportFacts(period: period, items: scoped.items.filter(groups.includes))
        let plannedItems = page.rows.filter { $0.status.countsAsWork && !$0.extra && groups.includes($0) }
        let plannedIDs = Set(plannedItems.map(\.reviewIdentity))
        planned = plannedItems.count
        completed = facts.completed.count
        extra = facts.extra
        var matched = Int.zero, outside = Int.zero, withoutDate = Int.zero, candidates = Int.zero
        var pairs = [Sample](), laterPartFinishes = Int.zero
        for item in facts.completed where !item.extra {
            try Task.checkCancellation()
            // The shared historical ledger uses the first reservation. A live
            // board also includes this week's later parts of the same task.
            let laterPart = !period.contains(item.planned) &&
                item.scheduleParts?.contains(where: { period.contains($0.day) }) == true
            guard plannedIDs.contains(item.reviewIdentity) else {
                guard !period.contains(item.planned), !laterPart else { throw PlanPolicy.invalid }
                if item.planned == nil { withoutDate += 1 } else { outside += 1 }
                continue
            }
            if laterPart { laterPartFinishes += 1 }
            matched += 1
            guard !parents.contains(item.id), item.remoteID.map(remoteParents.contains) != true,
                  !GanttScheduleSpan.isMilestone(item, settings: preferences.effectiveCapacity) else { continue }
            candidates += 1
            let seconds = item.actualSeconds
            guard let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog),
                  seconds > .zero else { continue }
            guard PlanCapacitySettings.estimatedRange.contains(estimate) else { throw PlanPolicy.invalid }
            pairs.append(Sample(id: item.reviewIdentity, title: item.title, estimate: estimate, actualSeconds: seconds))
        }
        finished = matched
        crossWeek = outside
        undated = withoutDate
        open = plannedItems.filter(\.isUnfinished).count
        unknown = plannedItems.filter { $0.status == .done && ($0.completed ?? .distantFuture) > now }.count
        completedElsewhere = planned - finished - open - unknown
        guard completedElsewhere >= .zero, matched == facts.finished + laterPartFinishes else { throw PlanPolicy.invalid }
        eligible = candidates
        samples = pairs.sorted {
            if abs($0.deltaSeconds) != abs($1.deltaSeconds) { return abs($0.deltaSeconds) > abs($1.deltaSeconds) }
            return $0.id.uuidString < $1.id.uuidString
        }
        estimated = pairs.reduce(.zero) { $0 + $1.estimate }
        actualSeconds = pairs.reduce(.zero) { $0 + $1.actualSeconds }
        over = pairs.filter { $0.deltaSeconds > .zero }.count
    }

    func insights(for lens: Lens) -> [String] {
        guard !empty else { return [] }
        var lines = [String]()
        if deltaSeconds != .zero { lines.append(Copy.variance(samples.count, seconds: deltaSeconds)) }
        if eligible > samples.count { lines.append(Copy.missed(eligible - samples.count)) }
        if open > .zero { lines.append(Copy.open(open)) }
        if extra + undated > .zero { lines.append(Copy.unplanned(extra + undated)) }
        lines.append(Copy.prompt(lens, completed))
        return lines
    }

    /// Clipboard output intentionally contains no task titles, identifiers, tags or notes.
    func summary(for lens: Lens) -> String {
        var lines = [Copy.title, dates, scope, effortSummary, Copy.effortNote, planSummary, outcomeSummary]
        if let outstandingSummary { lines.append(outstandingSummary) }
        lines += [Copy.definition, coverage, comparison, Copy.timingNote]
        lines += insights(for: lens)
        return lines.joined(separator: Copy.lineBreak)
    }
}
