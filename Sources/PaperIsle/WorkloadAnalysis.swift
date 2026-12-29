import Foundation
import IsleCore
import OSLog

enum WorkloadPolicy {
    static let capacityRange = 1...100
    static let defaultCapacity = 5
    static let repeatedMoves = 2
    static let soonDays = 2

    fileprivate static let query = "工作负荷搜索词"
    fileprivate static let invalidCapacity = Problem("每日容量须在 \(capacityRange.lowerBound) 到 \(capacityRange.upperBound) 项之间。")
    fileprivate static let invalidDay = Problem("所选日期不在当前工作负荷范围内。")
}

/// The chart is a rolling local week. The risk list covers every open task
/// in the selected scope, including tasks without plans or outside the chart.
struct WorkloadAnalysis: Sendable, Identifiable {
    enum Risk: String, CaseIterable, Sendable {
        case overdue = "已逾期", conflict = "排期超期", slipped = "计划已过"
        case soon = "临近截止", repeated = "反复改期", overload = "负荷超限"
    }

    enum Basis: String, CaseIterable, Sendable {
        case planned = "按计划", due = "按截止"
    }

    struct Day: Identifiable, Sendable {
        var id: Date { date }
        let date: Date
        let planned: Int
        let due: Int
        let plannedMinutes: Int
        let availableMinutes: Int
        let meetingMinutes: Int
        let unestimatedCount: Int
        let dailyCountLimit: Int
        fileprivate let scheduledCount: Int

        func isOverloaded(mode: PlanCapacitySettings.Mode, countLimit: Int) -> Bool {
            switch mode {
            case .hours:
                return plannedMinutes > availableMinutes || (availableMinutes == .zero && scheduledCount > .zero)
            case .count:
                return planned > min(dailyCountLimit, countLimit)
            }
        }
    }

    struct Row: Identifiable, Sendable {
        var id: UUID { task.id }
        let task: WorkloadScope.Row
        let risks: [Risk]
        let moves: Int
        fileprivate let plannedDay: Date?
        fileprivate let partDays: Set<Date>?
        fileprivate var plannedTime: Date? { task.schedule?.time ?? plannedDay }
    }

    let id = UUID()
    let inputID: UUID
    let measured: Date
    let zone = TimeZone.current
    let rows: [Row]
    let hierarchy: PlannerListHierarchy
    let days: [Day]
    let nextRefresh: Date
    let capacity: Int
    let mode: PlanCapacitySettings.Mode
    let dailyWorkMinutes: Int
    let atRisk: Int
    let counts: [Risk: Int]
    private static let order = Risk.allCases

    init(scope: WorkloadScope, now: Date, capacity: Int) throws {
        guard WorkloadPolicy.capacityRange.contains(capacity) else { throw WorkloadPolicy.invalidCapacity }
        var settings = PlanCapacitySettings()
        settings.mode = .count
        settings.dailyCountLimit = capacity
        try self.init(scope: scope, now: now, settings: settings, busy: [])
    }

    init(scope: WorkloadScope, now: Date, settings: PlanCapacitySettings,
         busy: [CalendarBusySpan] = []) throws {
        try Task.checkCancellation()
        guard WorkloadPolicy.capacityRange.contains(settings.dailyCountLimit) else {
            throw WorkloadPolicy.invalidCapacity
        }
        try settings.validate()
        try PlanPolicy.validateDate(now)
        guard scope.rows.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }

        let calendar = PlanPolicy.calendar
        let intervals = try Self.horizon(from: now, calendar: calendar)
        guard let today = intervals.first, let end = intervals.last?.end,
              let soonEnd = intervals.prefix(WorkloadPolicy.soonDays).last?.end else { throw PlanPolicy.invalid }
        let window = today.start..<end
        var planned = [Date: Int](), due = [Date: Int]()
        var plans = [Date?](), seen = Set<UUID>()
        var partDays = [UUID: Set<Date>]()
        plans.reserveCapacity(scope.rows.count)
        var refresh = today.end
        for task in scope.rows {
            try Task.checkCancellation()
            let item = task.item
            guard !item.missing, item.status == .todo || item.status == .doing,
                  seen.insert(task.id).inserted else { throw PlanPolicy.invalid }
            try PlanPolicy.validateDate(task.schedule?.day)
            try PlanPolicy.validateDate(task.schedule?.time)
            try PlanPolicy.validateDate(item.due)
            // A saved plan day can represent a different hour after travel.
            // Only schedule.time provides a real clock time for a conflict.
            let day = task.schedule.map { calendar.startOfDay(for: $0.day) }
            plans.append(day)
            if let parts = item.scheduleParts {
                let dates = Set(parts.map { calendar.startOfDay(for: $0.day) })
                partDays[task.id] = dates
                for date in dates where window.contains(date) { planned[date, default: .zero] += 1 }
            } else if let day, window.contains(day) {
                planned[day, default: .zero] += 1
            }
            if let deadline = item.due, window.contains(deadline) {
                due[calendar.startOfDay(for: deadline), default: .zero] += 1
                if deadline >= now && deadline < today.end {
                    refresh = min(refresh, deadline.addingTimeInterval(OmniTodayIndex.afterDeadline))
                }
            }
        }
        let summaries = DayCapacityEngine.summarize(
            days: intervals.map(\.start),
            items: scope.rows.map(\.item),
            allItems: scope.allItems,
            catalog: scope.catalog,
            dependencies: scope.dependencies,
            settings: settings,
            busy: busy,
            calendar: calendar
        )
        let days = intervals.map { interval in
            let summary = summaries[interval.start]
            return Day(
                date: interval.start,
                planned: planned[interval.start, default: .zero],
                due: due[interval.start, default: .zero],
                plannedMinutes: summary?.scheduledMinutes ?? .zero,
                availableMinutes: summary?.availableMinutes ?? settings.dailyWorkMinutes,
                meetingMinutes: summary?.meetingMinutes ?? .zero,
                unestimatedCount: summary?.unestimatedCount ?? .zero,
                dailyCountLimit: summary?.dailyCountLimit ?? settings.dailyCountLimit,
                scheduledCount: summary?.scheduledCount ?? .zero
            )
        }
        let overloaded = Set(days.lazy.filter {
            $0.isOverloaded(mode: settings.mode, countLimit: settings.dailyCountLimit)
        }.map(\.date))

        // The day's final load determines the risk for all its tasks,
        // independently of which task happened to pass the capacity limit.
        var rows = [Row](), atRisk = Int.zero
        rows.reserveCapacity(scope.rows.count)
        var counts = Dictionary(uniqueKeysWithValues: Risk.allCases.map { ($0, Int.zero) })
        for (task, day) in zip(scope.rows, plans) {
            try Task.checkCancellation()
            let deadline = task.item.due, plan = task.schedule?.time ?? day
            let reservations = partDays[task.id]
            var moves = Int.zero
            for move in task.item.moves {
                try Task.checkCancellation()
                if move.from != nil { moves += 1 }
            }
            var risks = [Risk]()
            if let deadline, deadline < now { risks.append(.overdue) }
            if let plan, let deadline, plan > deadline { risks.append(.conflict) }
            let last = reservations == nil ? day : task.item.lastScheduledDay
            if let last, last < today.start { risks.append(.slipped) }
            if let deadline, deadline >= now, deadline < soonEnd { risks.append(.soon) }
            if moves >= WorkloadPolicy.repeatedMoves { risks.append(.repeated) }
            if let reservations {
                if !reservations.isDisjoint(with: overloaded) { risks.append(.overload) }
            } else if let day, overloaded.contains(day) { risks.append(.overload) }
            if !risks.isEmpty { atRisk += 1 }
            for risk in risks { counts[risk, default: .zero] += 1 }
            rows.append(Row(task: task, risks: risks, moves: moves, plannedDay: day, partDays: reservations))
        }
        try rows.sort(by: Self.earlier)
        try Task.checkCancellation()
        self.inputID = scope.inputID
        self.measured = now
        self.rows = rows
        self.hierarchy = scope.hierarchy
        self.days = days
        self.nextRefresh = refresh
        self.capacity = settings.dailyCountLimit
        self.mode = settings.mode
        self.dailyWorkMinutes = settings.dailyWorkMinutes
        self.atRisk = atRisk
        self.counts = counts
        PlanArchivePolicy.log.debug("Workload analysed, tasks=\(rows.count), at risk=\(atRisk), overloaded days=\(overloaded.count), mode=\(settings.mode.rawValue, privacy: .public)")
    }

    private static func horizon(from now: Date, calendar: Calendar) throws -> [DateInterval] {
        var days = [DateInterval](), cursor = now
        for _ in Int.zero..<PlanPolicy.weekDays {
            guard let day = calendar.dateInterval(of: .day, for: cursor),
                  day.start <= cursor, cursor < day.end else { throw PlanPolicy.invalid }
            try PlanPolicy.validateDate(day.start)
            days.append(day)
            cursor = day.end
        }
        return days
    }

    private static func earlier(_ lhs: Row, _ rhs: Row) throws -> Bool {
        try Task.checkCancellation()
        if lhs.risks.first != rhs.risks.first {
            let left = lhs.risks.first.flatMap { order.firstIndex(of: $0) } ?? .max
            let right = rhs.risks.first.flatMap { order.firstIndex(of: $0) } ?? .max
            return left < right
        }
        let left = lhs.task.item.due ?? .distantFuture, right = rhs.task.item.due ?? .distantFuture
        if left != right { return left < right }
        // Stable sorting preserves the scope's original order for ties.
        return (lhs.plannedTime ?? .distantFuture) < (rhs.plannedTime ?? .distantFuture)
    }

    struct Section: Identifiable, Sendable {
        let id: Risk?
        let rows: [Row]
    }

    /// Filtering preserves earlier(_:_:)'s priority order. A less urgent
    /// sibling must not jump ahead of another task's overdue warning.
    func sections(for matches: [Row]) -> [Section] {
        guard !matches.isEmpty else { return [] }
        guard !hierarchy.isEmpty else { return [Section(id: nil, rows: matches)] }
        let grouped = Dictionary(grouping: matches) { $0.risks.first }
        return (Self.order.map(Optional.some) + [nil]).compactMap { risk in
            grouped[risk].map { Section(id: risk, rows: $0) }
        }
    }

    func results(risk: Risk? = nil, onlyRisk: Bool = false, day: Date? = nil, basis: Basis = .planned,
                 query: String = "") throws -> [Row] {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, WorkloadPolicy.query, limit: PlannerLayout.filterLimit)
        var deadlineRange: Range<Date>?
        if let day {
            try PlanPolicy.validateDate(day)
            guard days.contains(where: { $0.date == day }), zone == .current,
                  let interval = PlanPolicy.calendar.dateInterval(of: .day, for: day) else {
                throw WorkloadPolicy.invalidDay
            }
            if basis == .due { deadlineRange = interval.start..<interval.end }
        }
        let term = query.clean
        if risk == nil, !onlyRisk, day == nil, term.isEmpty { return rows }
        var matches = [String: Bool]()
        return try rows.filter { row in
            try Task.checkCancellation()
            if let deadlineRange {
                guard let due = row.task.item.due, deadlineRange.contains(due) else { return false }
            } else if let day, !(row.partDays?.contains(day) ?? (row.plannedDay == day)) { return false }
            if onlyRisk && row.risks.isEmpty { return false }
            if let risk, !row.risks.contains(risk) { return false }
            if term.isEmpty || row.task.item.title.localizedCaseInsensitiveContains(term) { return true }
            let path = row.task.path
            if let match = matches[path] { return match }
            let match = path.localizedCaseInsensitiveContains(term)
            matches[path] = match
            return match
        }
    }
}
