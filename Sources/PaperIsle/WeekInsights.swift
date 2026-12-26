import Foundation
import IsleCore

/// Pure weekly insights derived from a prevalidated plan and optional snapshot.
struct WeekInsights: Sendable {
    private enum Policy {
        static let periodUnit: ReportPeriod.Unit = .week
        static let remainingStatuses: [PlanStatus] = [.todo, .doing]
    }

    let facts: ReportFacts
    let snapshot: WeekTotals?
    let notes: WeekNotes?
    let moves: [PlanMove]
    let candidates: [WeekSchedule.Row]
    let conflicts: Set<UUID>
    let board: WeekSchedule
    let remaining: [PlanItem]

    init(start: Date, now: Date, items: [PlanItem], saved: WeekSnapshot?, workScope: PlanWorkScope, catalog: OmniCatalog?) throws {
        try Task.checkCancellation()
        try WeekPolicy.validate(start)
        guard items.count <= PlanPolicy.maxItems else { throw PlanPolicy.invalid }

        let period = try ReportPeriod(unit: Policy.periodUnit, focus: start, now: now)
        if let saved {
            try PlanPolicy.validateDate(saved.start)
            guard saved.start == start, period.start == start, saved.entries.count <= PlanPolicy.maxItems else {
                throw PlanPolicy.invalid
            }
        }

        let work = try workScope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }

        var seen = Set<UUID>()
        let scoped = try items.filter { item in
            try Task.checkCancellation()
            guard work.includes(item), !item.missing else { return false }
            guard seen.insert(item.reviewIdentity).inserted else { throw PlanArchivePolicy.invalidSync }
            try item.validate()
            return true
        }
        try Task.checkCancellation()
        let parents = Set(scoped.compactMap(\.localParentID))
        let facts = try ReportFacts(period: period, items: scoped, parents: parents)
        let (snapshot, notes) = try Self.resolveSnapshot(saved, scoped: scoped, work: work)

        var moves = [PlanMove]()
        for item in scoped where item.status.countsAsWork {
            try Task.checkCancellation()
            for move in item.moves where move.from != nil && period.contains(move.at) && move.at <= now {
                moves.append(move)
            }
        }

        let remaining = scoped.filter { Policy.remainingStatuses.contains($0.status) && period.contains($0.planned) }

        try Task.checkCancellation()
        let board = try WeekSchedule(items: scoped, start: start, workScope: workScope, catalog: catalog)
        let preview = try board.preview(.init())
        let candidates = preview.waiting.filter { preview.selectable.contains($0.id) }
        let firstNextDay = period.end
        let conflicts = Set(candidates.filter { $0.conflicts(on: firstNextDay) }.map(\.id))

        self.facts = facts
        self.snapshot = snapshot
        self.notes = notes
        self.moves = moves
        self.candidates = candidates
        self.conflicts = conflicts
        self.board = board
        self.remaining = remaining
    }

    private static func resolveSnapshot(_ saved: WeekSnapshot?, scoped: [PlanItem], work: PlanWorkScope.Resolution) throws -> (WeekTotals?, WeekNotes?) {
        guard let saved else { return (nil, nil) }
        try Task.checkCancellation()
        let originsByID = Dictionary(uniqueKeysWithValues: scoped.map { ($0.reviewIdentity, $0.origin) })
        var totals = WeekTotals()
        var matched = 0
        for entry in saved.entries {
            try Task.checkCancellation()
            guard work.allowsProject(entry.project?.id), originsByID[entry.id] == entry.origin else { continue }
            totals.record(entry)
            matched += 1
        }
        return (totals, !work.active && matched == saved.entries.count ? saved.notes : nil)
    }
}
