import Foundation
import IsleCore
import OSLog

/// Eligibility comes from the full dependency graph, membership from the same
/// personal page that draws today's rows. No forecast is a second task or log.
struct TodayPriorityList: Sendable {
    struct Pick: Identifiable, Sendable {
        let row: OmniTodayIndex.Row
        let rank: TodayPriorityRank
        let pinned: Bool
        var id: UUID { row.item.reviewIdentity }
    }

    struct Context: Sendable {
        let items: [PlanItem]
        let catalog: OmniCatalog?
        let preferences: PlanPreferences
        let dependencies: [PlanDependency]
        let pending: Bool

        func graph(values: ActionPreferences.Values, now: Date) throws -> ActionSnapshot {
            guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
            try values.validate()
            try preferences.validate()
            try PlanDependencyValidator.validate(dependencies, items: items)
            return try ActionSnapshot(items: items, catalog: catalog, preferences: preferences,
                                      dependencies: dependencies, rules: values.rules, now: now)
        }

        func usable(_ row: OmniTodayIndex.Row) -> Bool {
            row.canInspect && !row.hasChildren && row.group != .completed && row.item.isUnfinished &&
                (row.item.origin != .omniFocus || (catalog != nil && !pending))
        }

        func eligible(_ row: OmniTodayIndex.Row, in graph: ActionSnapshot) -> ActionSnapshot.Action? {
            guard usable(row), let action = graph.actions[row.id], action.item == row.item,
                  action.state == .ready else { return nil }
            return action
        }

        // Grades affect ordering only. The original page still determines
        // membership, and a hidden ancestor can supply a child's grade.
        func grades(now: Date) throws -> [UUID: TodayPriorityRank.Grade] {
            guard var config = preferences.quadrantConfig,
                  config.tagIDs[.q1] != nil || config.tagIDs[.q2] != nil else { return [:] }
            config.horizon = .allActive
            config.hideUnavailable = false
            config.showCompleted = false
            do {
                let projection = try PlanQuadrantProjection.build(items: items, preferences: preferences,
                    filter: .init(focus: now), catalog: catalog, dependencies: dependencies,
                    config: config, today: now, omniEnabled: catalog != nil, now: now)
                var grades = [UUID: TodayPriorityRank.Grade]()
                for (quadrant, rows) in projection.buckets {
                    for row in rows {
                        try Task.checkCancellation()
                        grades[row.item.reviewIdentity] = .init(quadrant: quadrant, inherited: row.inherited,
                                                               conflict: row.conflict)
                    }
                }
                return grades
            } catch {
                try Task.checkCancellation()
                PlanArchivePolicy.log.notice("Daily priorities omitted unavailable quadrant grades")
                return [:]
            }
        }
    }

    let picks: [Pick]

    init(page: OmniTodayIndex.Page, context: Context, values: ActionPreferences.Values, now: Date) throws {
        try PlanPolicy.validateDate(now)
        guard !page.unavailable, page.folderLabel == nil, page.nextRefresh > now else {
            throw PlanArchivePolicy.stale
        }
        guard values.rules.recommend, page.pending > .zero else { picks = []; return }
        let zone = TimeZone.current
        var day = PlanPolicy.calendar
        day.timeZone = zone
        let graph = try context.graph(values: values, now: now)
        let grades = try context.grades(now: now)
        let current = values.current(on: now)
        let settings = context.preferences.effectiveCapacity
        let maximum = ActionRules.Limits.count.upperBound
        var best = [Pick](), order = Int.zero
        for group in OmniTodayIndex.Group.allCases where group != .completed {
            for row in page.rows(in: group) {
                try Task.checkCancellation()
                let item = row.item
                guard !current || !values.ignored.contains(item.reviewIdentity),
                      let action = context.eligible(row, in: graph) else { continue }
                let pinned = current && values.focus.contains(item.reviewIdentity)
                let step = PlanNextStep(item: item, now: now, calendar: day, catalog: context.catalog,
                                        settings: settings, schedule: row.schedule)
                let next = step?.nextStart.flatMap { start in
                    step?.nextHasTime == true && start > now && day.isDate(start, inSameDayAs: now) ? start : nil
                }
                // A local date without a clock includes the entire civil day;
                // never mark it overdue at midnight or outrank a timed deadline.
                var effective = item
                effective.due = action.due
                let overdue = PlanDeadline.hasPassed(effective, at: now, calendar: day)
                let dueToday = action.due.map { day.isDate($0, inSameDayAs: now) } ?? false
                let deadline = PlanDeadline.isDateOnly(effective, calendar: day) ? action.due.flatMap {
                    day.date(byAdding: .day, value: WeekPolicy.next, to: $0)
                } : action.due
                let rank = TodayPriorityRank(pinned: pinned, overdue: overdue, active: step?.active == true,
                    dueToday: dueToday, deadline: deadline, next: next, idleDays: step?.idleDays,
                    flagged: action.flagged, running: row.running, order: order,
                    grade: grades[item.reviewIdentity], zone: zone)
                order += 1
                let index = best.firstIndex { rank < $0.rank } ?? best.endIndex
                guard index < maximum else { continue }
                best.insert(Pick(row: row, rank: rank, pinned: pinned), at: index)
                if best.count > maximum { best.removeLast() }
            }
        }
        // Do not lose manually chosen priorities when the configured number
        // of automatic suggestions is smaller than the user's pinned set.
        guard zone == .current else { throw PlanArchivePolicy.stale }
        picks = Array(best.prefix(max(values.rules.count, best.prefix(while: \.pinned).count)))
    }

    /// Return an updated local preference value. No plan or external write.
    static func choosing(_ choice: ActionPreferences.Values.Selection, row: OmniTodayIndex.Row,
                         context: Context, values: ActionPreferences.Values, now: Date) throws -> ActionPreferences.Values {
        let graph = try context.graph(values: values, now: now)
        guard values.rules.recommend, context.usable(row), context.items.contains(row.item) else {
            throw PlanArchivePolicy.stale
        }
        if case .focus = choice, context.eligible(row, in: graph) == nil {
            throw Problem(Message.blocked)
        }
        let active = Set(context.items.lazy.filter(\.isUnfinished).map(\.reviewIdentity))
        var updated = values
        updated.focus.formIntersection(active)
        updated.ignored.formIntersection(active)
        try updated.choose(choice, item: row.item, now: now)
        return updated
    }

    private enum Message {
        static let blocked = "任务暂不可执行，请先核对等待状态、前置任务或同步结果。"
    }
}
