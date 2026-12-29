import CoreTransferable
import Foundation
import IsleCore
import UniformTypeIdentifiers

/// Only open tasks from these two calendar weeks are eligible. The same index
/// validates the preview and the store's final transaction.
struct WeekSchedule: Sendable {
    final class Row: Identifiable, Sendable {
        let item: PlanItem
        private let bounds: GanttDateBounds?
        var id: UUID { item.id }
        var title: String { item.title }
        let day: Date
        var origin: PlanOrigin { item.origin }
        var status: PlanStatus { item.status }
        var extra: Bool { item.extra }
        var pinned: Bool { item.schedulePinned == true }
        var locked: Bool { pinned || item.moves.count >= PlanPolicy.maxMoves }
        let originalClock: PlanClock?
        private let remoteClock: PlanClock?
        private let inherited: Date?
        func targetClock(on day: Date) -> PlanClock? {
            item.plannedClock ?? (day == item.remotePlan ? remoteClock : nil)
        }
        let project: PlanFacet?
        let due: Date?

        fileprivate init(item: PlanItem, day: Date, project: PlanFacet?, limits: GanttDateBounds.Index,
                         catalog: OmniCatalog?) {
            self.item = item
            self.day = day
            self.project = project
            originalClock = DayTimelineLayout.resolvedClock(for: item, on: day, catalog: catalog)
            remoteClock = item.remotePlan.flatMap { MoveCapacity.clock(for: item, target: $0, catalog: catalog) }
            inherited = item.remoteID.flatMap { limits.catalog?.plannedDates?[$0] }
            // A scoped review can omit a parent. Block that assignment only.
            let resolved = try? limits.resolve(item)
            bounds = resolved
            due = item.origin == .omniFocus && catalog == nil
                ? item.due : (resolved?.deadline(item.due) ?? item.due)
        }

        fileprivate func validate(on day: Date) throws {
            guard let bounds else { throw PlanArchivePolicy.stale }
            try bounds.validateBatchDay(item, on: day, inherited: inherited)
        }

        func conflicts(on day: Date) -> Bool {
            (try? validate(on: day)) == nil
        }
    }

    struct Preview {
        var waiting = [Row]()
        var selectable = Set<UUID>()
        var byDay = [Date: [Row]]()
        var changed = [Row]()
        var changedByDay = [Date: [Row]]()
        var conflicts = Set<UUID>()
    }

    private enum Rules {
        static let invalidWeek = Problem("周起点无效，或下周已超出可排期范围。")
        static let invalidTarget = Problem("只能改到下周的有效日期。")
        static let empty = Problem("还没有安排需要改期的任务。")
        static let unchanged = Problem("目标日期与现有计划日相同。")
        static let otherSelection = Problem("还有选中任务未安排。请选择日期或清除选择。")
        static let pinned = Problem("任务已固定，请先在任务详情中取消固定。")
    }

    let start: Date
    let days: [Date]
    let hierarchy: PlannerListHierarchy
    private let rows: [Row]
    private let byID: [UUID: Row]
    private let next: Date
    private let zone = TimeZone.current

    init(items: [PlanItem], start: Date, workScope: PlanWorkScope = .init(), catalog: OmniCatalog? = nil,
         constraintCatalog: OmniCatalog? = nil, includeHierarchy: Bool = false) throws {
        try Task.checkCancellation()
        let calendar = PlanPolicy.calendar
        try PlanPolicy.validateDate(start)
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard let interval = calendar.dateInterval(of: .weekOfYear, for: start), interval.start == start,
              let following = calendar.dateInterval(of: .weekOfYear, for: interval.end) else {
            throw Rules.invalidWeek
        }
        let dates = try (0..<PlanPolicy.weekDays).map { offset -> Date in
            guard let value = calendar.date(byAdding: .day, value: offset, to: following.start) else {
                throw Rules.invalidWeek
            }
            let date = calendar.startOfDay(for: value)
            try PlanPolicy.validateDate(date)
            guard date < following.end else { throw Rules.invalidWeek }
            return date
        }
        guard Set(dates).count == PlanPolicy.weekDays else { throw Rules.invalidWeek }

        let work = try workScope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        // Use the latest directory for local and Markdown tasks too. A stored
        // display path may predate a project rename or a change of customer.
        var projects = [String: PlanFacet]()
        for project in try catalog?.projectFacets() ?? [] { projects[project.id] = project }
        // Retained local copies obey the same saved constraints as quickMove.
        // The hidden directory cannot expand scope or provide project labels.
        let limits = try GanttDateBounds.Index(timeBlocks: items, catalog: catalog ?? constraintCatalog)
        var rows = [Row](), byID = [UUID: Row]()
        var visible = [PlanItem]()
        for item in items {
            try Task.checkCancellation()
            if includeHierarchy, !item.missing, item.status.countsAsWork, work.includes(item) {
                visible.append(item)
            }
            guard let planned = item.planned else { continue }
            try PlanPolicy.validateDate(planned)
            guard planned >= start, planned < following.end, !item.missing, item.scheduleParts == nil,
                  item.status == .todo || item.status == .doing else { continue }
            try item.validate()
            guard work.includes(item) else { continue }
            let project = item.project.map { projects[$0.id] ?? $0 }
            let row = Row(item: item, day: calendar.startOfDay(for: planned), project: project, limits: limits,
                          catalog: catalog)
            rows.append(row)
            byID[item.id] = row
        }
        self.start = start
        self.next = following.start
        self.days = dates
        // Context can cross weeks, but never consult the hidden constraint
        // directory for a title or add an ancestor to the move index.
        self.hierarchy = includeHierarchy ? try PlannerListHierarchy(items: visible, catalog: catalog) : .empty
        self.rows = rows.sorted { $0.day < $1.day }
        self.byID = byID
    }

    static func checkReason(_ value: String) throws {
        guard value.utf8.count <= PlanPolicy.maxReason * MemoryLayout<Unicode.Scalar>.size,
              value.count <= PlanPolicy.maxReason,
              value.rangeOfCharacter(from: PlanPolicy.singleLine) == nil else { throw PlanArchivePolicy.reason }
    }

    private func movable(_ id: UUID) throws -> Row {
        guard let row = byID[id] else { throw PlanArchivePolicy.stale }
        guard !row.pinned else { throw Rules.pinned }
        guard !row.locked else { throw PlanArchivePolicy.historyFull }
        return row
    }

    /// An invalid assignment must never be displayed as valid. A deadline
    /// conflict, however, remains in the draft so it can be repaired in place.
    private func checkChanges(_ changes: [UUID: Date], preview: Bool) throws -> Set<UUID> {
        guard zone == .current else { throw PlanArchivePolicy.stale }
        var conflicts = Set<UUID>()
        guard changes.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        for (id, target) in changes {
            try Task.checkCancellation()
            let row = try movable(id)
            guard days.contains(target) else { throw Rules.invalidTarget }
            guard target != row.day else { throw Rules.unchanged }
            do { try row.validate(on: target) }
            catch {
                guard preview else { throw error }
                conflicts.insert(id)
            }
        }
        return conflicts
    }

    /// Returns the single-line reason used for every move. Check the original
    /// text before trimming so pasted line breaks cannot be silently accepted.
    func validate(changes: [UUID: Date], reason: String) throws -> String {
        guard !changes.isEmpty else { throw Rules.empty }
        try Self.checkReason(reason)
        let cleaned = reason.clean
        guard !cleaned.isEmpty else { throw PlanArchivePolicy.reason }
        _ = try checkChanges(changes, preview: false)
        return cleaned
    }

    func preview(_ draft: WeekScheduleDraft) throws -> Preview {
        guard draft.selected.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        var result = Preview(conflicts: try checkChanges(draft.changes, preview: true))
        for row in rows {
            let date = draft.changes[row.id] ?? row.day
            if date < next {
                result.waiting.append(row)
                if !row.locked { result.selectable.insert(row.id) }
            } else {
                result.byDay[date, default: []].append(row)
            }
        }
        guard draft.selected.isSubset(of: result.selectable) else { throw PlanArchivePolicy.stale }
        for day in days {
            let changed = (result.byDay[day] ?? []).filter { draft.changes[$0.id] != nil }
            guard !changed.isEmpty else { continue }
            result.changedByDay[day] = changed
            result.changed.append(contentsOf: changed)
        }
        return result
    }

    /// If a staged task is dragged back to its original day, drop the change.
    func assigning(_ ids: Set<UUID>, to day: Date, draft: WeekScheduleDraft) throws -> WeekScheduleDraft {
        guard zone == .current else { throw PlanArchivePolicy.stale }
        guard days.contains(day) else { throw Rules.invalidTarget }
        guard !ids.isEmpty, ids.count <= PlanPolicy.maxItems else { throw Rules.empty }
        var updated = draft
        for id in ids {
            let row = try movable(id)
            updated.changes[id] = row.day == day ? nil : day
        }
        updated.selected.subtract(ids)
        return updated
    }

    func drop(_ payloads: [WeekScheduleTransfer], session: UUID, on day: Date,
              draft: WeekScheduleDraft) throws -> WeekScheduleDraft {
        guard payloads.count == WeekScheduleTransfer.single, let payload = payloads.first,
              payload.session == session else { throw PlanArchivePolicy.stale }
        let row = try movable(payload.task)
        guard (draft.changes[row.id] ?? row.day) == payload.from else { throw PlanArchivePolicy.stale }
        let ids: Set<UUID> = draft.selected.contains(row.id) ? draft.selected : [row.id]
        return try assigning(ids, to: day, draft: draft)
    }

    func apply(_ draft: inout WeekScheduleDraft, commit: ([UUID: Date], String) throws -> Void) throws {
        guard draft.selected.isEmpty else { throw Rules.otherSelection }
        guard !draft.reasonRejected else { throw PlanArchivePolicy.reason }
        let reason = try validate(changes: draft.changes, reason: draft.reason)
        try commit(draft.changes, reason)
        draft = WeekScheduleDraft()
    }
}

struct WeekScheduleDraft: Equatable, Sendable {
    var selected = Set<UUID>()
    var changes = [UUID: Date]()
    var reason = ""
    var reasonRejected = false
    func contains(_ id: UUID) -> Bool { selected.contains(id) || changes[id] != nil }
    var dirty: Bool { !selected.isEmpty || !changes.isEmpty || !reason.isEmpty || reasonRejected }
    var canApply: Bool { !changes.isEmpty && selected.isEmpty && !reasonRejected && !reason.clean.isEmpty }

    // Keep rejected input separate from recoverable drag and write errors.
    mutating func editReason(_ value: String) {
        do {
            try WeekSchedule.checkReason(value)
            reason = value
            reasonRejected = false
        } catch { reasonRejected = true }
    }
}

/// No task contents or personal paths are placed on the dragging pasteboard.
struct WeekScheduleTransfer: Codable, Transferable {
    private static let type = UTType(exportedAs: "local.paperisle.mac.plan-schedule", conformingTo: .data)
    static let single = 1
    let session: UUID
    let task: UUID
    let from: Date
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: type).visibility(.ownProcess)
    }
}
