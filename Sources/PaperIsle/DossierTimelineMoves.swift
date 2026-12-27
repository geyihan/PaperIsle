import Foundation

/// The caller supplies each visible leaf occurrence once, before any display limits.
struct DossierTimelineMoves: Equatable, Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case first, resumed, earlier, later, removed, sameDay

        var label: String {
            switch self {
            case .first: "首次记录排期"
            case .resumed: "重新排期"
            case .earlier: "提前"
            case .later: "推迟"
            case .removed: "撤排"
            case .sameDay: "同日调整"
            }
        }
    }

    private enum Count {
        static let unit = 1
    }

    private let calendar: Calendar
    private var counts = [Kind: Int]()
    private(set) var unknown = Int.zero, affectedTasks = Int.zero
    private(set) var earlierDays = Int.zero, laterDays = Int.zero

    var first: Int { counts[.first, default: .zero] }
    var resumed: Int { counts[.resumed, default: .zero] }
    var earlier: Int { counts[.earlier, default: .zero] }
    var later: Int { counts[.later, default: .zero] }
    var removed: Int { counts[.removed, default: .zero] }
    var sameDay: Int { counts[.sameDay, default: .zero] }
    /// Match weekly review: changes from a dated schedule include removals.
    var rescheduled: Int { earlier + later + sameDay + removed }
    var total: Int { counts.values.reduce(.zero, +) }

    init(zone: TimeZone = .current) {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        self.calendar = calendar
    }

    // A report needs the count before the optional timeline is opened.
    // Only a verified change from a dated schedule qualifies, including removal.
    static func rescheduledCount(for item: PlanItem, now: Date) throws -> Int {
        try PlanPolicy.validateDate(now)
        guard item.moves.count <= PlanPolicy.moveLimit(for: item.origin) else { throw PlanPolicy.invalid }
        var count = Int.zero
        for move in item.moves {
            if try observed(move, now: now), move.from != nil { count += Count.unit }
        }
        return count
    }

    private static func observed(_ move: PlanMove, now: Date) throws -> Bool {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(move.at)
        try PlanPolicy.validateDate(move.from)
        try PlanPolicy.validateDate(move.to)
        return move.at <= now && move.from != move.to
    }

    /// A stored original day has no known edit timestamp. It can establish a
    /// previous schedule, but cannot create a timeline event on its own.
    mutating func record(_ item: PlanItem, now: Date, emit: (Int, PlanMove, Kind) -> Void) throws {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        try PlanPolicy.validateDate(item.original)
        guard item.moves.count <= PlanPolicy.moveLimit(for: item.origin) else { throw PlanPolicy.invalid }
        var previouslyScheduled = item.original != nil
        var affected = false
        for (index, move) in item.moves.enumerated() {
            guard try Self.observed(move, now: now) else {
                unknown += Count.unit
                continue
            }
            let kind: Kind
            switch (move.from, move.to) {
            case (nil, _):
                kind = previouslyScheduled ? .resumed : .first
            case (.some, nil):
                kind = .removed
            case let (from?, to?):
                // Compare civil dates even where a daylight-saving change skips midnight.
                guard let start = calendar.ordinality(of: .day, in: .era, for: from),
                      let end = calendar.ordinality(of: .day, in: .era, for: to)
                else { throw PlanPolicy.invalid }
                if end < start {
                    earlierDays += start - end
                    kind = .earlier
                } else if end > start {
                    laterDays += end - start
                    kind = .later
                } else {
                    kind = .sameDay
                }
            }
            previouslyScheduled = true
            if !affected {
                affectedTasks += Count.unit
                affected = true
            }
            counts[kind, default: .zero] += Count.unit
            emit(index, move, kind)
        }
    }
}
