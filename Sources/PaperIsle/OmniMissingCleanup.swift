import Foundation
import IsleCore

/// Decide eligibility from one complete snapshot. The store rebuilds the
/// review before committing, including references held outside the planner.
enum OmniMissingCleanup {
    static let empty = Problem("请选择要清理的失联副本。")

    enum Protection: String, Sendable {
        case time = "本机工时"
        case note = "本机备注", extra = "临时工作", schedule = "本机排期", moves = "改期记录"
        case linked = "文档关联", week = "周快照", series = "重复任务", abnormal = "数据异常"
    }

    struct Row: Sendable, Identifiable {
        let item: PlanItem
        let protection: Protection?
        var id: UUID { item.id }
    }

    struct Preview: Sendable, Identifiable {
        let id = UUID()
        let version: UUID
        let items: [PlanItem]
    }

    struct Review: Sendable {
        let version: UUID
        let rows: [Row]
        let duplicateTitles: Set<String>

        init(items: [PlanItem], weeks: [WeekSnapshot], links: [TaskLink], version: UUID) throws {
            try Task.checkCancellation()
            guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
            guard weeks.count <= WeekPolicy.maxWeeks else { throw WeekPolicy.full }
            guard links.count <= TaskLinkArchivePolicy.maxItems else { throw TaskLinkArchivePolicy.full }
            var ids = Set<UUID>(), remoteIDs = Set<String>(), live = Int.zero
            for item in items {
                try Task.checkCancellation()
                try item.validate()
                guard ids.insert(item.id).inserted else { throw PlanArchivePolicy.stale }
                if let remote = item.remoteID {
                    guard remoteIDs.insert(remote).inserted else { throw PlanArchivePolicy.invalidSync }
                    if !item.missing { live += 1 }
                }
            }
            guard live <= PlanPolicy.maxRemote else { throw PlanArchivePolicy.full }
            try WeekIdentities.validate(items)
            let references = try References(items: items, weeks: weeks, links: links)
            var rows = [Row]()
            var titles = Set<String>(), duplicates = Set<String>()
            for item in items where item.origin == .omniFocus && item.missing {
                try Task.checkCancellation()
                guard let remote = item.remoteID else { throw PlanArchivePolicy.invalidSync }
                if !titles.insert(item.title).inserted { duplicates.insert(item.title) }
                rows.append(Row(item: item, protection: references.protection(for: item, remote: remote)))
            }
            try Task.checkCancellation()
            self.version = version
            self.rows = rows
            duplicateTitles = duplicates
        }

        /// Stable source order makes the approved list comparable at commit.
        /// Reject the whole selection if even one row is unavailable.
        func preview(selection: Set<UUID>) throws -> Preview {
            try Task.checkCancellation()
            guard !selection.isEmpty else { throw empty }
            guard selection.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
            var items = [PlanItem]()
            for row in rows {
                try Task.checkCancellation()
                guard selection.contains(row.id) else { continue }
                guard row.protection == nil else { throw PlanArchivePolicy.stale }
                items.append(row.item)
            }
            guard items.count == selection.count else { throw PlanArchivePolicy.stale }
            return Preview(version: version, items: items)
        }
    }

    private struct References {
        private var saved = Set<UUID>()
        private var linked = Set<String>()
        private var series: Set<String>

        init(items: [PlanItem], weeks: [WeekSnapshot], links: [TaskLink]) throws {
            series = WeekIdentities.series(in: items)
            var starts = Set<Date>(), remaining = WeekPolicy.maxEntries
            for week in weeks {
                try Task.checkCancellation()
                try WeekPolicy.validate(week.start)
                try PlanPolicy.validateDate(week.savedAt)
                try week.notes.validate()
                guard starts.insert(week.start).inserted else { throw WeekPolicy.invalid }
                guard week.entries.count <= remaining else { throw WeekPolicy.full }
                remaining -= week.entries.count
                for entry in week.entries {
                    try Task.checkCancellation()
                    saved.insert(entry.id)
                }
            }

            // The link archive is authoritative even if the task's projected
            // key is absent. Pending reservations have no remote identity.
            var ids = Set<UUID>(), counts = [EntryKey: Int](), pending = [EntryKey: Set<String>]()
            for link in links {
                try Task.checkCancellation()
                try link.validate()
                guard ids.insert(link.id).inserted else { throw TaskLinkArchivePolicy.stale }
                counts[link.key, default: .zero] += 1
                guard counts[link.key, default: .zero] <= TaskLinkPolicy.maxPerDocument else {
                    throw TaskLinkArchivePolicy.documentFull
                }
                if let remote = link.remoteID {
                    guard linked.insert(remote).inserted else { throw TaskLinkArchivePolicy.duplicateID }
                    if let source = TaskLinkPolicy.occurrenceSource(remote) { series.insert(source) }
                } else {
                    let name = Organization.key(link.title)
                    guard pending[link.key, default: []].insert(name).inserted else {
                        throw TaskLinkArchivePolicy.pending
                    }
                }
            }
        }

        func protection(for item: PlanItem, remote: String) -> Protection? {
            // Legacy snapshots may still point at the original UUID after
            // the active occurrence acquired a separate review identity.
            if saved.contains(item.id) || saved.contains(item.reviewIdentity) { return .week }
            if item.reviewID != nil || series.contains(remote) || TaskLinkPolicy.isOccurrenceID(remote) {
                return .series
            }
            if !item.documentKeys.isEmpty || linked.contains(remote) { return .linked }
            if OmniSafety.hasRecordedTime(item) { return .time }
            if !item.note.isEmpty || item.progressLog != nil { return .note }
            if item.extra { return .extra }
            if !item.moves.isEmpty { return .moves }
            if item.planned != item.remotePlan { return .schedule }
            // A never-moved mirror has a single original day, possibly nil.
            // OmniFocus cannot supply a local "doing" state.
            if item.original != item.planned || item.status == .doing { return .abnormal }
            return nil
        }
    }
}
