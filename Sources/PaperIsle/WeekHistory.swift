import Foundation
import IsleCore

extension WeekTotals {
    var plannedShare: Double? { occurrences == .zero ? nil : Double(total) / Double(occurrences) }
    var plannedPercent: Int? { plannedShare.map { Int(($0 * Double(PlanPolicy.percent)).rounded()) } }
    var extraPercent: Int? { plannedPercent.map { PlanPolicy.percent - $0 } }
}

/// Each week contributes its own commitments. A task carried over to another week
/// appears there too, but its cumulative move counter must never be summed twice.
struct WeekHistory: Sendable {
    static let length = 12
    private static let invalid = Problem("周次或快照不一致，无法计算历史统计。")

    struct Point: Identifiable, Sendable {
        enum Source: Sendable, Equatable { case archived, live, missing }
        let start: Date
        let source: Source
        let counts: WeekTotals
        var id: Date { start }
    }

    struct Group: Identifiable, Sendable {
        let id: String
        let path: String
        let counts: WeekTotals
    }

    struct Movement: Identifiable, Sendable {
        let id: UUID
        let title: String
        let count: Int
        let latestWeek: Date
    }

    let points: [Point]
    let totals: WeekTotals
    let projects: [Group]
    let tags: [Group]
    let movements: [Movement]

    private struct Groups {
        let kind: PlanGroup
        private var counts = [String: WeekTotals]()
        private var latest = [String: PlanFacet]()

        init(_ kind: PlanGroup) { self.kind = kind }

        mutating func record(_ entry: WeekEntry, in facet: PlanFacet?) throws {
            let id = facet?.id ?? PlanProjection.unassigned
            if let facet, latest[id] != facet {
                try facet.validate()
                guard id != PlanProjection.unassigned else { throw WeekHistory.invalid }
                latest[id] = facet
            }
            counts[id, default: WeekTotals()].record(entry)
        }

        func rows() -> [Group] {
            counts.compactMap { key, value -> Group? in
                guard value.occurrences > .zero else { return nil }
                return Group(id: key, path: latest[key]?.fullName ?? kind.unassigned, counts: value)
            }.sorted { a, b in
                if a.counts.occurrences != b.counts.occurrences { return a.counts.occurrences > b.counts.occurrences }
                let order = a.path.localizedStandardCompare(b.path)
                return order == .orderedSame ? a.id < b.id : order == .orderedAscending
            }
        }
    }

    static func make(start: Date, snapshots: [WeekSnapshot], live: WeekSnapshot) throws -> Self {
        try Task.checkCancellation()
        try WeekPolicy.validate(start)
        guard live.start == start, snapshots.count <= WeekPolicy.maxWeeks else { throw invalid }
        let dates = (0..<length).reversed().compactMap { WeekPolicy.shift(start, by: -$0) }
        guard let first = dates.first, dates.last == start else { throw invalid }
        var saved = [Date: WeekSnapshot]()
        for snapshot in snapshots {
            try Task.checkCancellation()
            let date = snapshot.start
            try WeekPolicy.validate(date)
            guard date >= first, date <= start else { continue }
            guard saved.updateValue(snapshot, forKey: date) == nil else { throw invalid }
        }

        var totals = WeekTotals(), points = [Point]()
        var projects = Groups(.project), tags = Groups(.tag)
        var moves = [UUID: Movement]()
        for date in dates {
            try Task.checkCancellation()
            let frozen = saved[date]
            guard let snapshot = frozen ?? (date == start ? live : nil) else {
                points.append(Point(start: date, source: .missing, counts: WeekTotals()))
                continue
            }
            guard snapshot.entries.count <= PlanPolicy.maxItems else { throw invalid }
            var seen = Set<UUID>()
            for entry in snapshot.entries {
                try Task.checkCancellation()
                guard seen.insert(entry.id).inserted, (Int.zero...PlanPolicy.moveLimit(for: entry.origin)).contains(entry.moveCount),
                      entry.tags.count <= PlanPolicy.maxTags else { throw invalid }
                totals.record(entry)
                try projects.record(entry, in: entry.project)
                if entry.tags.isEmpty {
                    try tags.record(entry, in: nil)
                } else {
                    var visited = Set<String>()
                    for tag in entry.tags {
                        guard visited.insert(tag.id).inserted else { throw invalid }
                        try tags.record(entry, in: tag)
                    }
                }
                guard entry.status.countsAsWork else { continue }
                let highest = max(entry.moveCount, moves[entry.id]?.count ?? .zero)
                if highest > .zero {
                    try PlanPolicy.check(entry.title, "任务名", limit: PlanPolicy.maxTitle)
                    moves[entry.id] = Movement(id: entry.id, title: entry.title, count: highest, latestWeek: date)
                }
            }
            points.append(Point(start: date, source: frozen == nil ? .live : .archived, counts: snapshot.stats))
        }

        try Task.checkCancellation()
        let ranking = moves.values.sorted { a, b in
            if a.count != b.count { return a.count > b.count }
            let order = a.title.localizedStandardCompare(b.title)
            return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
        }
        return Self(points: points, totals: totals, projects: projects.rows(), tags: tags.rows(), movements: ranking)
    }
}
