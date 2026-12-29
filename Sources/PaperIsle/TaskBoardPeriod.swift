import Foundation

/// The board has its own date cursor. Changing it does not move a task or
/// change the calendar's selection, the saved column order or a column limit.
struct TaskBoardPeriod: Hashable, Sendable {
    enum Unit: String, CaseIterable, Identifiable, Sendable {
        case day = "日", week = "周", month = "月"
        var id: Self { self }

        fileprivate var scope: PlanScope {
            switch self {
            case .day: .day
            case .week: .week
            case .month: .month
            }
        }
    }

    enum Subset: String, CaseIterable, Identifiable, Sendable {
        case period = "本期", doing = "进行中", done = "已完成"
        case overdue = "此前未完成", unscheduled = "未排期"
        var id: Self { self }
    }

    var unit: Unit { didSet { interval = Self.bounds(unit, focus) } }
    var focus: Date { didSet { interval = Self.bounds(unit, focus) } }
    var subset: Subset
    private(set) var interval: DateInterval

    init(unit: Unit = .day, focus: Date = PlanPolicy.calendar.startOfDay(for: .now),
         subset: Subset = .period) {
        self.unit = unit
        self.focus = focus
        self.subset = subset
        interval = Self.bounds(unit, focus)
    }

    /// Resolve the calendar once per cursor change rather than once per card.
    /// An invalid cursor must not accidentally select today's work.
    private static func bounds(_ unit: Unit, _ focus: Date) -> DateInterval {
        guard (try? PlanPolicy.validateDate(focus)) != nil else {
            return DateInterval(start: PlanPolicy.earliest, duration: .zero)
        }
        return PlanFilter(scope: unit.scope, focus: focus).interval
    }

    func validate() throws {
        try PlanPolicy.validateDate(focus)
        guard interval.start < interval.end, contains(focus) else { throw PlanPolicy.invalid }
    }

    var title: String {
        guard interval.duration > .zero else { return unit.rawValue }
        return PlanFilter(scope: unit.scope, focus: focus).title
    }

    private static let maxSteps = PlanPolicy.calendar.dateComponents(
        [.day], from: PlanPolicy.earliest, to: PlanPolicy.latest
    ).day ?? .zero

    func shifting(_ steps: Int) -> Date? {
        guard interval.duration > .zero, (-Self.maxSteps...Self.maxSteps).contains(steps) else { return nil }
        return PlanFilter(scope: unit.scope, focus: focus).shifting(steps)
    }

    private static func contains(_ date: Date, in interval: DateInterval) -> Bool {
        date >= interval.start && date < interval.end
    }

    static func explicitEnd(for item: PlanItem, schedule: OmniPlanSchedule?, catalog: OmniCatalog?,
                            settings: PlanCapacitySettings) -> Date? {
        guard item.scheduleParts == nil, let days = item.durationDays,
              days > PlanCapacitySettings.durationDaysRange.lowerBound,
              let start = item.planned ?? schedule?.day else { return nil }
        return GanttScheduleSpan.resolve(for: item, planned: start, catalog: catalog,
                                         settings: settings)?.estimatedEnd
    }

    func contains(_ date: Date) -> Bool {
        Self.contains(date, in: interval)
    }

    struct Metrics: Equatable, Sendable {
        fileprivate let id: UUID
        fileprivate let finished: Bool
        let inPeriod: Bool
        let overdue: Bool
        let unscheduled: Bool
        let actualSeconds: Int
        let firstPartIndex: Int?
        let partCount: Int
        let totalParts: Int

        func matches(_ subset: Subset, lane: TaskBoardLane?) -> Bool {
            switch subset {
            case .period: inPeriod
            case .doing: inPeriod && !finished && lane == .doing
            case .done: inPeriod && finished
            case .overdue: overdue
            case .unscheduled: unscheduled
            }
        }
    }

    /// Parent and leaf records share the same cutoff. Only dated spans from
    /// the validated snapshot can contribute, independently of the finish.
    static func actualSeconds(for item: PlanItem, in interval: DateInterval, now: Date) -> Int {
        guard let log = item.workLog, item.status.countsAsWork, !item.missing,
              interval.duration > .zero, now > interval.start,
              (try? PlanPolicy.validateDate(now)) != nil else { return .zero }
        return log.seconds(in: DateInterval(start: interval.start, end: min(now, interval.end)))
    }

    func actualSeconds(for item: PlanItem, now: Date) -> Int {
        Self.actualSeconds(for: item, in: interval, now: now)
    }

    static func metrics(in interval: DateInterval, for item: PlanItem, inheritedDay: Date?,
                        explicitEnd: Date?, deadline: Date?, now: Date = .now) -> Metrics {
        let id = item.reviewIdentity
        let finished = item.status == .done
        let parts = item.scheduleParts ?? []
        guard interval.duration > .zero, parts.count <= PlanSchedulePart.maximumCount,
              item.status.countsAsWork, !item.missing, (try? PlanPolicy.validateDate(now)) != nil else {
            return Metrics(id: id, finished: finished, inPeriod: false, overdue: false,
                           unscheduled: false, actualSeconds: .zero, firstPartIndex: nil,
                           partCount: .zero, totalParts: .zero)
        }
        var first: Int?
        var count = Int.zero
        let calendar = PlanPolicy.calendar
        for (index, part) in parts.enumerated() {
            guard let day = part.displayDay(in: calendar), contains(day, in: interval) else { continue }
            if first == nil { first = index }
            count += 1
        }
        let seconds = actualSeconds(for: item, in: interval, now: now)
        let scheduled: Bool
        let last: Date?
        if let part = parts.last {
            // A split task reserves only the individual days, never the gaps.
            scheduled = count > .zero
            last = part.displayDay(in: calendar)
        } else if let start = item.planned ?? inheritedDay {
            // A declared duration includes its final civil day. Time estimates
            // alone do not reserve further dates or contribute to actual work.
            let end = explicitEnd ?? start
            scheduled = start < interval.end && end >= interval.start
            last = end
        } else {
            scheduled = false
            last = nil
        }
        let member: Bool
        if finished {
            member = item.completed.map { $0 <= now && contains($0, in: interval) } == true
        } else {
            member = scheduled || deadline.map { contains($0, in: interval) } == true || seconds > .zero
        }
        // Browsing a future period cannot turn a future reservation into a missed one.
        let cutoff = interval.start <= now ? interval.start : PlanPolicy.calendar.startOfDay(for: now)
        let missed = last.map { $0 < cutoff } == true || deadline.map { $0 < cutoff } == true
        return Metrics(id: id, finished: finished, inPeriod: member,
                       overdue: !finished && missed, unscheduled: !finished && last == nil,
                       actualSeconds: seconds, firstPartIndex: first, partCount: count, totalParts: parts.count)
    }

    func metrics(for card: TaskBoardScope.Card, now: Date = .now) -> Metrics {
        Self.metrics(in: interval, for: card.item, inheritedDay: card.inheritedDay,
                     explicitEnd: card.explicitEnd, deadline: card.deadline, now: now)
    }

    /// Summarize after authorization, source, group and search, before the
    /// optional subset. Backlog counts are separate views, never added to total.
    struct Summary: Sendable {
        private var counted = Set<UUID>()
        private(set) var total = Int.zero, doing = Int.zero, done = Int.zero
        private(set) var overdue = Int.zero, unscheduled = Int.zero, actualSeconds = Int.zero

        mutating func includeParent(_ item: PlanItem, seconds: Int) {
            guard !item.missing, item.status.countsAsWork, seconds > .zero, seconds <= PlanWorkPolicy.maxSeconds,
                  counted.insert(item.reviewIdentity).inserted else { return }
            actualSeconds += seconds
        }

        mutating func include(_ card: TaskBoardScope.Card, metrics: Metrics, lane: TaskBoardLane?) {
            guard card.id == metrics.id, counted.insert(card.id).inserted else { return }
            actualSeconds += metrics.actualSeconds
            if metrics.overdue { overdue += 1 }
            if metrics.unscheduled { unscheduled += 1 }
            guard metrics.inPeriod else { return }
            total += 1
            if card.finished { done += 1 }
            else if lane == .doing { doing += 1 }
        }
    }
}
