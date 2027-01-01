import Foundation
import IsleCore

/// The selected week's entries determine membership and order. Only the matching
/// current task may supply an action target, even after renaming or rescheduling.
struct WeekFollowUp: Sendable {
    enum Filter: String, CaseIterable, Sendable {
        case open = "待跟进", done = "已完成", cancelled = "已取消", unavailable = "不可用", all = "全部"
    }

    private enum Labels {
        static let query = "跟进搜索词"
        static let removed = "本机计划已移除"
        static let mismatch = "任务来源不一致"
        static let missing = "OmniFocus 来源未找到"
        static let uncertain = "无法确认原来的重复任务实例"
    }

    struct Row: Identifiable, Sendable {
        let entry: WeekEntry
        let date: Date
        let current: PlanItem?
        let unavailableReason: String?

        var id: UUID { entry.id }
        var filter: Filter {
            switch current?.status {
            case .todo, .doing: return .open
            case .done: return .done
            case .cancelled: return .cancelled
            case nil: return .unavailable
            }
        }
        var moved: Bool {
            guard let current else { return false }
            guard let planned = current.planned else { return true }
            return !WeekPolicy.calendar.isDate(date, inSameDayAs: planned)
        }
        var canEdit: Bool { current != nil }
        var canToggle: Bool {
            guard let current else { return false }
            return current.origin != .omniFocus && current.status != .cancelled && !current.closedLocalOccurrence
        }

        fileprivate init(entry: WeekEntry, date: Date, candidate: PlanItem?) {
            self.entry = entry
            self.date = date
            if let candidate {
                if candidate.origin != entry.origin {
                    unavailableReason = Labels.mismatch
                } else if candidate.missing {
                    unavailableReason = Labels.missing
                } else {
                    current = candidate
                    unavailableReason = nil
                    return
                }
            } else {
                unavailableReason = entry.origin == .omniFocus ? Labels.uncertain : Labels.removed
            }
            current = nil
        }

        fileprivate func matches(_ term: String) -> Bool {
            func contains(_ title: String, _ project: PlanFacet?, _ tags: [PlanFacet]) -> Bool {
                title.localizedCaseInsensitiveContains(term) ||
                    project?.fullName.localizedCaseInsensitiveContains(term) == true ||
                    tags.contains { $0.fullName.localizedCaseInsensitiveContains(term) }
            }
            if term.isEmpty || contains(entry.title, entry.project, entry.tags) { return true }
            guard let current else { return false }
            return contains(current.title, current.project, current.tags)
        }
    }

    let rows: [Row]
    private let counts: [Filter: Int]

    init(week: WeekSnapshot, items: [PlanItem]) throws {
        try Task.checkCancellation()
        guard week.entries.count <= PlanPolicy.maxItems, items.count <= PlanPolicy.maxItems else {
            throw PlanArchivePolicy.full
        }
        try WeekPolicy.validate(week.start)
        try PlanPolicy.validateDate(week.savedAt)
        try week.notes.validate()
        let days = PlanFilter(scope: .week, focus: week.start).dates
        guard days.count == PlanPolicy.weekDays, days.first == week.start else { throw WeekPolicy.invalidStart }

        var ids = Set<UUID>(), remotes = Set<String>()
        for entry in week.entries {
            try Task.checkCancellation()
            guard days.indices.contains(entry.day), ids.insert(entry.id).inserted else { throw WeekPolicy.invalid }
            try PlanPolicy.validateDate(days[entry.day])
        }
        var seen = Set<UUID>(), matches = [UUID: PlanItem]()
        for item in items {
            try Task.checkCancellation()
            try item.validate()
            guard seen.insert(item.id).inserted else { throw PlanArchivePolicy.stale }
            if let remoteID = item.remoteID, !remotes.insert(remoteID).inserted {
                throw PlanArchivePolicy.invalidSync
            }
            if ids.contains(item.reviewIdentity) { matches[item.reviewIdentity] = item }
        }
        try WeekIdentities.validate(items)
        var rows = [Row](), counts = [Filter: Int]()
        rows.reserveCapacity(week.entries.count)
        for entry in week.entries {
            try Task.checkCancellation()
            let row = Row(entry: entry, date: days[entry.day], candidate: matches[entry.id])
            counts[row.filter, default: .zero] += 1
            rows.append(row)
        }
        self.rows = rows
        self.counts = counts
    }

    func count(_ filter: Filter) -> Int {
        filter == .all ? rows.count : counts[filter, default: .zero]
    }

    func search(_ query: String, filter: Filter) throws -> [Row] {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, Labels.query, limit: PlannerLayout.filterLimit)
        let term = query.clean
        if term.isEmpty && filter == .all { return rows }
        return try rows.filter { row in
            try Task.checkCancellation()
            return (filter == .all || row.filter == filter) && row.matches(term)
        }
    }
}
