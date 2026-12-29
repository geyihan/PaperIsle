import Foundation

struct TodayPriorityRank: Comparable, Sendable {
    private enum Constants {
        static let conflict = "分级冲突"
        static let activeReason = "当前时段"
        static let overdueReason = "已过截止"
        static let dueTodayReason = "今天截止"
        static let nextSlotSuffix = " 开始"
        static let flaggedReason = "已加旗标"
        static let idleDaysSuffix = " 天未投入"
        static let runningReason = "进行中"
        static let fallbackReason = "今日待办"
    }

    private enum Category: Int, Comparable {
        case active
        case overdue
        case dueToday
        case nextSlot
        case flagged
        case idle
        case running
        case todayTodo

        // Time constraints precede discretionary work. Within the latter
        // group importance is compared before the remaining signals.
        var window: Self { min(self, .flagged) }

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    struct Grade: Sendable {
        let quadrant: PlanQuadrant
        var inherited = false
        var conflict = false
    }

    private enum Importance: Int {
        case urgent, important, normal

        init(_ grade: Grade?) {
            switch grade?.quadrant {
            case .q1: self = .urgent
            case .q2: self = .important
            default: self = .normal
            }
        }
    }

    let reason: String

    private let pinned: Bool
    private let category: Category
    private let relevantTime: Date?
    private let importance: Importance
    private let idleDays: Int
    private let order: Int

    init(
        pinned: Bool,
        overdue: Bool,
        active: Bool,
        dueToday: Bool,
        deadline: Date?,
        next: Date?,
        idleDays: Int?,
        flagged: Bool,
        running: Bool,
        order: Int,
        grade: Grade? = nil,
        zone: TimeZone = .current
    ) {
        let resolved = Self.resolve(
            overdue: overdue,
            active: active,
            dueToday: dueToday,
            deadline: deadline.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil },
            next: next,
            idleDays: idleDays,
            flagged: flagged,
            running: running,
            zone: zone
        )
        self.pinned = pinned
        self.category = resolved.category
        self.relevantTime = resolved.relevantTime
        self.idleDays = resolved.idleDays ?? .zero
        self.importance = Importance(grade)
        self.order = order
        if let grade, importance != .normal || grade.conflict {
            var parts = [grade.quadrant.title]
            if grade.conflict { parts.append(Constants.conflict) }
            if grade.inherited { parts.append(PlanQuadrantUI.inherited) }
            if category != .todayTodo { parts.insert(resolved.reason, at: .zero) }
            self.reason = parts.joined(separator: OmniTodayUI.separator)
        } else {
            self.reason = resolved.reason
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pinned == rhs.pinned
            && lhs.category == rhs.category
            && lhs.importance == rhs.importance
            && lhs.relevantTime == rhs.relevantTime
            && lhs.idleDays == rhs.idleDays
            && lhs.order == rhs.order
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.pinned != rhs.pinned {
            return lhs.pinned
        }
        if lhs.category.window != rhs.category.window {
            return lhs.category.window < rhs.category.window
        }
        if let timeOrder = compareOptionalDateAscending(lhs.relevantTime, rhs.relevantTime) {
            return timeOrder
        }
        if lhs.importance != rhs.importance { return lhs.importance.rawValue < rhs.importance.rawValue }
        if lhs.category != rhs.category { return lhs.category < rhs.category }
        if lhs.idleDays != rhs.idleDays { return lhs.idleDays > rhs.idleDays }
        return lhs.order < rhs.order
    }

    private static func resolve(
        overdue: Bool,
        active: Bool,
        dueToday: Bool,
        deadline: Date?,
        next: Date?,
        idleDays: Int?,
        flagged: Bool,
        running: Bool,
        zone: TimeZone
    ) -> (category: Category, relevantTime: Date?, idleDays: Int?, reason: String) {
        if active {
            return (.active, nil, nil, Constants.activeReason)
        }
        if overdue {
            return (.overdue, deadline, nil, Constants.overdueReason)
        }
        if dueToday {
            return (.dueToday, deadline, nil, Constants.dueTodayReason)
        }
        if let next, let clock = PlanClock(date: next, in: zone) {
            return (.nextSlot, next, nil, clock.label + Constants.nextSlotSuffix)
        }
        if flagged {
            return (.flagged, nil, nil, Constants.flaggedReason)
        }
        if let idleDays, idleDays >= ActionRules.Limits.recent {
            return (.idle, nil, idleDays, "\(idleDays)\(Constants.idleDaysSuffix)")
        }
        if running {
            return (.running, nil, nil, Constants.runningReason)
        }
        return (.todayTodo, nil, nil, Constants.fallbackReason)
    }

    private static func compareOptionalDateAscending(_ lhs: Date?, _ rhs: Date?) -> Bool? {
        switch (lhs, rhs) {
        case let (lhsDate?, rhsDate?):
            return lhsDate == rhsDate ? nil : lhsDate < rhsDate
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return nil
        }
    }

}
