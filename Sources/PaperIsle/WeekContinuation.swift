import Foundation
import IsleCore

/// The review authorizes the visible occurrence set. Lookup in the current
/// archive can remove rows but must never introduce a new task or occurrence.
enum WeekContinuation {
    static let empty = Problem("当前复盘范围内没有可继续安排的未完成任务。")
    static let changed = Problem("复盘范围或日期已变化，请重新预览。")

    static func input(analysis: WeekVariance, focus: Date, items: [PlanItem], version: UUID,
                      omniEnabled: Bool, now: Date, catalog: OmniCatalog? = nil) throws -> SmartBatchInput {
        try PlanPolicy.validateDate(focus)
        try PlanPolicy.validateDate(now)
        let calendar = PlanPolicy.calendar
        guard items.count <= PlanPolicy.maxItems, analysis.rows.count <= PlanPolicy.maxItems,
              let week = calendar.dateInterval(of: .weekOfYear, for: focus),
              week.start <= now, analysis.cutoff >= week.start, analysis.cutoff <= min(week.end, now)
        else { throw changed }
        var visible = [UUID: WeekVariance.Row]()
        for row in analysis.rows where row.canOpen && !row.completed {
            try Task.checkCancellation()
            guard row.origin != .omniFocus || omniEnabled else { continue }
            guard row.current?.container != true, row.current?.milestone != true,
                  row.current != nil || row.seconds > .zero || row.original != nil else { continue }
            guard visible.updateValue(row, forKey: row.id) == nil else { throw changed }
        }
        // A parent with unscheduled children can have its own review minutes,
        // but only a leaf in the full hierarchy can receive a new reservation.
        let access = GanttMove.Access(catalog: omniEnabled ? catalog : nil, items: items)
        var candidates = [PlanItem](), seen = Set<UUID>()
        for item in items {
            try Task.checkCancellation()
            guard let row = visible[item.reviewIdentity] else { continue }
            guard seen.insert(item.reviewIdentity).inserted, row.matches(item) else { throw changed }
            guard item.isUnfinished, access.canSchedule(item) else { continue }
            try item.validate()
            // An intentional deferral out of this week must not be undone.
            if row.current == nil, row.original != nil, item.planned == nil { continue }
            if row.current == nil, let planned = item.lastScheduledDay, planned < week.start { continue }
            candidates.append(item)
        }
        guard !candidates.isEmpty else { throw empty }
        let input = SmartBatchInput(source: .nextWeek, day: week.end, version: version,
                                    omniEnabled: omniEnabled, items: candidates, now: now)
        _ = try input.endExclusive()
        return input
    }
}
