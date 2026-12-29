import Foundation
import IsleCore

/// Targets recur every Monday. The project identity is stable across renames.
/// Callers supply the authorized task set, not calendar cells or day summaries.
struct ProjectWeeklyGoals: Sendable {
    static let minuteRange = 1...(PlanClock.minutesPerDay * PlanPolicy.weekDays)
    static let invalid = Problem("请输入 \(minuteRange.lowerBound) 至 \(minuteRange.upperBound) 的整数分钟。")
    private static let full = Problem("最多可设置 \(PlanPolicy.maxPreferences) 个项目的每周目标。")
    private static let textLimit = String(minuteRange.upperBound).count
    private static let percent = "%"

    static func parse(_ raw: String) throws -> Int {
        guard !raw.isEmpty, raw.utf8.count <= textLimit,
              raw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let minutes = Int(raw), minuteRange.contains(minutes) else { throw invalid }
        return minutes
    }

    static func validate(_ goals: [String: Int]?) throws {
        guard let goals else { return }
        guard goals.count <= PlanPolicy.maxPreferences else { throw full }
        guard !goals.isEmpty, goals.keys.allSatisfy(TaskLinkPolicy.validID) else { throw PlanPolicy.invalid }
        guard goals.values.allSatisfy(minuteRange.contains) else { throw invalid }
    }

    static func localOnly(_ goals: [String: Int]?, items: [PlanItem]) -> [String: Int]? {
        guard let goals else { return nil }
        let local = Set(items.lazy.filter { $0.origin != .omniFocus }.compactMap { $0.project?.id })
        let retained = goals.filter { local.contains($0.key) }
        return retained.isEmpty ? nil : retained
    }

    /// Local projects exist only through their tasks. Release the preference
    /// when deleting or reassigning the last one, never on a filtered read,
    /// cancellation, or the temporary disappearance of a remote directory.
    static func retaining(_ goals: [String: Int], from previous: [PlanItem], in next: [PlanItem],
                          catalog: OmniCatalog?) -> [String: Int]? {
        var absent = Set(goals.keys.filter { $0.hasPrefix(PlanPolicy.localPrefix) })
        guard !absent.isEmpty else { return goals }
        for item in next {
            if let id = item.project?.id { absent.remove(id) }
            if absent.isEmpty { return goals }
        }
        for project in catalog?.projects ?? [] { absent.remove(project.id) }
        var kept = goals
        for item in previous where item.origin != .omniFocus {
            guard let project = item.project, absent.remove(project.id) != nil,
                  (try? PlanFacet.local(project.name)) == project else { continue }
            kept.removeValue(forKey: project.id)
        }
        return kept.isEmpty ? nil : kept
    }

    struct Row: Identifiable, Sendable {
        let id: String
        let name: String
        let targetMinutes: Int?
        let actualSeconds: Int
        let futureMinutes: Int
        let idle: Bool

        var gapMinutes: Int? {
            targetMinutes.map { max(.zero, $0 - actualSeconds / PlanWorkPolicy.secondsPerMinute - futureMinutes) }
        }

        /// Rounding up could turn a shortfall of one second into a completed goal.
        var rate: String {
            guard let targetMinutes, minuteRange.contains(targetMinutes) else { return PlanCalendarLayout.valueMissing }
            return String(actualSeconds * PlanPolicy.percent / (targetMinutes * PlanWorkPolicy.secondsPerMinute)) + percent
        }

        var boost: Bool { idle && (gapMinutes ?? .zero) > .zero }
    }

    private struct Effort {
        var actual = Int.zero
        var future = Int.zero
        var idle = true
    }

    let rows: [Row]

    init(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?, groups: WeekBaseline.Groups,
         start: Date, now: Date, directory: [PlanFacet] = []) throws {
        try WeekPolicy.validate(start)
        try PlanPolicy.validateDate(now)
        try Self.validate(preferences.weeklyProjectGoals)
        let calendar = PlanPolicy.calendar
        guard items.count <= PlanPolicy.maxItems, directory.count <= OmniCatalog.maxProjects,
              let end = WeekPolicy.shift(start, by: WeekPolicy.next),
              let since = calendar.date(byAdding: .day, value: -ActionRules.Limits.recent, to: now)
        else { throw PlanPolicy.invalid }
        let week = DateInterval(start: start, end: end)
        let elapsed = DateInterval(start: start, end: max(start, min(now, end)))
        let recent = DateInterval(start: since, end: now)
        var projects = [String: PlanFacet](), totals = [String: Effort](), seen = Set<UUID>()
        for project in directory {
            try Task.checkCancellation()
            try project.validate()
            guard projects.updateValue(project, forKey: project.id) == nil else { throw PlanPolicy.invalid }
        }
        for item in items {
            try Task.checkCancellation()
            guard seen.insert(item.reviewIdentity).inserted else { throw PlanArchivePolicy.invalidSync }
            guard let project = item.project, !item.missing,
                  item.origin != .omniFocus || catalog != nil, groups.includes(item) else { continue }
            try item.validate()
            if !item.status.countsAsWork {
                if item.origin != .omniFocus, preferences.weeklyProjectGoals?[project.id] != nil,
                   projects[project.id] == nil { projects[project.id] = project }
                continue
            }
            if projects[project.id] == nil { projects[project.id] = project }
            var value = totals[project.id] ?? Effort()
            if let work = item.workLog {
                value.actual += work.seconds(in: elapsed)
                if value.idle && work.seconds(in: recent) > .zero { value.idle = false }
            }
            if item.isUnfinished, !groups.suppressesMinutes(item),
               !GanttScheduleSpan.isMilestone(item, settings: preferences.effectiveCapacity) {
                value.future += Self.reserved(item, week: week, now: now, catalog: catalog, calendar: calendar)
            }
            totals[project.id] = value
        }

        // Only visible project names are disambiguated. Neither paths nor task
        // titles are persisted alongside the IDs in preferences.
        var paths = [String: [String]]()
        for project in projects.values {
            try Task.checkCancellation()
            paths[project.fullName, default: []].append(project.id)
        }
        let suffix = try PlanProjectLabels.distinguish(paths)
        rows = try projects.values.map { project in
            try Task.checkCancellation()
            let total = totals[project.id] ?? Effort()
            return Row(id: project.id, name: project.fullName + (suffix[project.id] ?? ""),
                       targetMinutes: preferences.weeklyProjectGoals?[project.id],
                       actualSeconds: total.actual, futureMinutes: total.future, idle: total.idle)
        }.sorted { lhs, rhs in
            try Task.checkCancellation()
            if (lhs.targetMinutes == nil) != (rhs.targetMinutes == nil) { return lhs.targetMinutes != nil }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }

    /// An open block is already current. A floating date with no clock counts
    /// only on later days. Never invent an estimate from the default grid size.
    private static func reserved(_ item: PlanItem, week: DateInterval, now: Date, catalog: OmniCatalog?,
                                 calendar: Calendar) -> Int {
        if let parts = item.scheduleParts {
            return parts.reduce(.zero) { total, part in
                guard part.uses(calendar.timeZone), part.day >= week.start, part.day < week.end,
                      let span = try? part.interval(calendar: calendar), span.start > now else { return total }
                return total + part.minutes
            }
        }
        guard let day = item.planned, day < week.end,
              let estimate = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog),
              PlanCapacitySettings.estimatedRange.contains(estimate) else { return .zero }
        guard let clock = DayTimelineLayout.resolvedClock(for: item, on: day, catalog: catalog, calendar: calendar)
        else { return day >= week.start && day > calendar.startOfDay(for: now) ? estimate : .zero }
        guard let minute = clock.exactDate(on: day, in: calendar.timeZone),
              let offset = try? DayTimelineLayout.syncedOffset(for: item, start: minute, catalog: catalog)
        else { return .zero }
        let begin = minute.addingTimeInterval(offset)
        guard begin > now else { return .zero }
        let unit = GanttSlotPlan.secondsPerMinute
        let finish = begin.addingTimeInterval(TimeInterval(estimate) * unit)
        let duration = min(week.end, finish).timeIntervalSince(max(week.start, begin))
        return max(.zero, Int(duration / unit))
    }
}
