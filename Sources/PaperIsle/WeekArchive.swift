import Foundation
import IsleCore

/// A read-only index for the lifetime of the archive popover. Keep the existing
/// snapshot arrays shared and precompute the seven civil dates just once.
struct WeekArchive: Sendable {
    enum Filter: String, CaseIterable, Sendable {
        case all = "全部", open = "未完成", delayed = "延期"

        func includes(_ stats: WeekTotals) -> Bool {
            switch self {
            case .all: return true
            case .open: return stats.open > .zero
            case .delayed: return stats.delayed > .zero
            }
        }
    }

    struct Row: Identifiable, Sendable {
        let start: Date
        let range: String
        let stats: WeekTotals
        var id: Date { start }
    }

    private struct Record: Sendable {
        let week: WeekSnapshot
        let dates: [String]
        let row: Row

        init(_ snapshot: WeekSnapshot) throws {
            let keys = try (0..<PlanPolicy.weekDays).map { offset -> String in
                guard let date = WeekPolicy.calendar.date(byAdding: .day, value: offset, to: snapshot.start)
                else { throw WeekPolicy.invalidStart }
                return WeekPolicy.key(date)
            }
            guard let first = keys.first, let last = keys.last else { throw WeekPolicy.invalidStart }
            week = snapshot
            dates = keys
            row = Row(start: snapshot.start, range: first + Format.separator + last, stats: snapshot.stats)
        }

        func matches(_ term: String) throws -> Bool {
            if term.isEmpty || dates.contains(where: { $0.contains(term) }) { return true }
            let notes = week.notes
            for text in [notes.summary, notes.problems, notes.improvements] {
                if text.localizedCaseInsensitiveContains(term) { return true }
            }
            for entry in week.entries {
                try Task.checkCancellation()
                if entry.title.localizedCaseInsensitiveContains(term) { return true }
            }
            return false
        }
    }

    private enum Format {
        static let separator = " 至 "
        static let query = "周复盘搜索词"
    }

    private let records: [Record]

    init(snapshots: [WeekSnapshot]) throws {
        try Task.checkCancellation()
        guard snapshots.count <= WeekPolicy.maxWeeks else { throw WeekPolicy.full }
        var dates = Set<Date>(), records = [Record]()
        var count = 0
        for snapshot in snapshots {
            try Task.checkCancellation()
            try WeekPolicy.validate(snapshot.start)
            try snapshot.notes.validate()
            guard dates.insert(snapshot.start).inserted else { throw WeekPolicy.invalid }
            count += snapshot.entries.count
            guard count <= WeekPolicy.maxEntries else { throw WeekPolicy.full }
            records.append(try Record(snapshot))
        }
        self.records = records.sorted { $0.row.start > $1.row.start }
    }

    func search(_ query: String, filter: Filter = .all) throws -> [Row] {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, Format.query, limit: PlannerLayout.filterLimit)
        let term = query.clean
        var rows = [Row]()
        for record in records where filter.includes(record.row.stats) {
            try Task.checkCancellation()
            if try record.matches(term) { rows.append(record.row) }
        }
        return rows
    }
}
