import Foundation
import IsleCore

/// One execution is one row. A work span belongs to its calendar week, while
/// an estimate comparison belongs to the single week in which the task ended.
struct WeekVariance: Sendable {
    enum Outcome: Sendable {
        case finished, moved, adjusted, open, otherWeek, unknown, added, extra, outside, unplanned
    }

    struct Row: Identifiable, Sendable {
        let id: UUID
        let taskID: UUID
        let origin: PlanOrigin
        let title: String
        let canOpen: Bool
        let original: WeekBaseline.Entry?
        let current: WeekBaseline.Entry?
        let seconds: Int
        let estimate: Int?
        let cumulative: Int
        let estimatedAtCapture: Bool
        let outcome: Outcome
        let changes: Int
        let completed: Bool
        let candidate: Bool

        var delta: Int? {
            guard candidate, let estimate, cumulative > .zero else { return nil }
            return cumulative - estimate * PlanWorkPolicy.secondsPerMinute
        }

        func matches(_ item: PlanItem) -> Bool {
            canOpen && id == item.reviewIdentity && taskID == item.id &&
            origin == item.origin && !item.missing && item.status.countsAsWork
        }
    }

    struct Project: Identifiable, Sendable {
        let id: String
        let name: String
        var minutes = Int.zero, seconds = Int.zero, missing = Int.zero
        var planned = Int.zero, finished = Int.zero
    }

    struct Point: Identifiable, Sendable {
        let start: Date
        let minutes: Int?
        let missing: Int
        let unlogged: Int
        let seconds: Int
        let closed: Bool
        var delta: Int? {
            guard closed, let minutes, minutes > .zero, missing == .zero, unlogged == .zero,
                  seconds > .zero else { return nil }
            return seconds - minutes * PlanWorkPolicy.secondsPerMinute
        }
        var id: Date { start }
    }

    let capturedAt: Date?
    let isConfirmed: Bool
    let initialCapture: Date?
    let zone: String?
    let cutoff: Date
    let ongoing: Bool
    private(set) var rows = [Row]()
    private(set) var progress = [WeekReflectionProgress]()
    private(set) var estimates = [Row]()
    private(set) var projects = [Project]()
    private(set) var weeklyGoals = [ProjectWeeklyGoals.Row]()
    private(set) var trend = [Point]()
    private(set) var planned = Int.zero, finished = Int.zero, cancelled = Int.zero
    private(set) var added = Int.zero, removed = Int.zero, adjusted = Int.zero
    private(set) var minutes = Int.zero, missing = Int.zero, seconds = Int.zero, outside = Int.zero
    private(set) var overSeconds = Int.zero, underSeconds = Int.zero, comparable = Int.zero
    private(set) var forecast: (id: UUID, value: WeekForecast.Result)?
    var hasBaseline: Bool { capturedAt != nil }
    var empty: Bool { rows.isEmpty && cancelled == .zero }
    var recorded: Int { rows.lazy.filter { $0.seconds > .zero }.count }

    init(scoped: [PlanItem], schedules: OmniPlanSchedules, groups reservations: WeekBaseline.Groups,
         preferences: PlanPreferences, filter: PlanFilter,
         page: PlanProjection, parents: Set<UUID>, remoteParents: Set<String>, catalog: OmniCatalog?,
         period: ReportPeriod, history: WeekBaselineArchive.History) throws {
        try history.validate()
        let start = period.start
        let saved = history.baseline(for: start, calendar: period.calendar)
        if let saved, saved.capturedAt > period.now { throw WeekBaselinePolicy.stale }
        capturedAt = saved?.capturedAt
        isConfirmed = saved?.isConfirmed == true
        initialCapture = saved?.confirmation?.automatic?.capturedAt
        zone = saved?.zone
        cutoff = min(period.end, period.now)
        ongoing = period.now < period.end
        let interval = DateInterval(start: start, end: cutoff)
        let settings = preferences.effectiveCapacity
        let authorized = Set(page.rows.map(\.reviewIdentity))
        var originals = [UUID: WeekBaseline.Entry]()
        for entry in saved?.entries ?? [] { originals[entry.id] = entry }
        // Completion weeks are half-open. A capture at precisely 00:00 next
        // Monday must never become the first estimate for the preceding week.
        // A next-week plan confirmed on Sunday already contains observations.
        let eligible = history.prior(to: period.end)
        let earliest = eligible.firstEntries(through: cutoff)

        var groups = [String: Project](), visible = [PlanItem](), seen = Set<UUID>()
        let now = period.now
        let eligibleProjects = PlanProgressRequest.eligibleProjectIDs(in: catalog)
        for item in scoped {
            try Task.checkCancellation()
            let id = item.reviewIdentity
            guard !item.missing, seen.insert(id).inserted else { throw PlanArchivePolicy.invalidSync }
            let previous = originals[id].flatMap { $0.origin == item.origin ? $0 : nil }
            let remote = item.remoteID
            guard reservations.includes(item) else { continue }
            guard item.status.countsAsWork else {
                if previous != nil { cancelled += 1 }
                continue
            }
            let reference = item.planned ?? schedules[item]?.day ?? filter.focus
            guard authorized.contains(id) ||
                    DayRoutineModel.visibleForReport(item, referenceDay: reference,
                        time: filter.hideUnavailable ? page.timeIndex : nil, catalog: catalog, calendar: period.calendar)
            else { continue }
            visible.append(item)
            // A text-only update may have no reservation or time entry. Keep
            // it separate from the statistical rows and never use an offline
            // directory to grant access to remote task details.
            if item.progressLog != nil, reservations.canInspect(item),
               PlanProgressRequest.eligible(item, omniEnabled: catalog != nil, catalog: catalog,
                                            eligibleProjects: eligibleProjects),
               let group = WeekReflectionProgress(item: item, period: period) {
                progress.append(group)
            }
            let parent = parents.contains(item.id) || remote.map(remoteParents.contains) == true
            let current = try WeekBaseline.Entry.reservation(item, in: period, catalog: catalog,
                                                             settings: settings, container: reservations.suppressesMinutes(item))
            let base = saved == nil ? (item.extra ? nil : current) : previous
            let spent = item.workLog?.seconds(in: interval) ?? .zero
            let done = item.status == .done && period.contains(item.completed) && (item.completed ?? .distantFuture) <= now
            guard current != nil || base != nil || spent > .zero || done else { continue }

            let shifted = base != nil && current == nil
            let changed = base != nil && current != nil && base != current
            let joined = saved != nil && base == nil && current != nil && !item.extra
            if shifted { removed += 1 }
            if changed { adjusted += 1 }
            if joined { added += 1 }

            let projectID = item.project?.id ?? PlanProjection.unassigned
            var project = groups[projectID] ?? Project(id: projectID, name: item.project?.fullName ?? PlanPolicy.unknown)
            if let base {
                planned += 1
                project.planned += 1
                if done { finished += 1; project.finished += 1 }
                if let duration = base.minutes {
                    minutes += duration
                    project.minutes += duration
                } else if !base.container && !base.milestone {
                    missing += 1
                    project.missing += 1
                }
            } else { outside += spent }
            seconds += spent
            project.seconds += spent
            groups[projectID] = project

            let outcome: Outcome
            if base == nil {
                if item.extra { outcome = .extra }
                else if joined { outcome = .added }
                else if item.planned == nil { outcome = .unplanned }
                else { outcome = .outside }
            } else if done { outcome = .finished }
            else if item.status == .done {
                outcome = (item.completed ?? .distantFuture) > now ? .unknown : .otherWeek
            } else if shifted { outcome = .moved }
            else { outcome = changed ? .adjusted : .open }

            let frozen = earliest[WeekBaseline.Identity(item)]
            // A missing estimate in a real baseline must stay missing. Never
            // silently substitute one that was set after the work was finished.
            let estimate = frozen != nil ? frozen?.estimate :
                PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog)
            let candidate = done && !parent && !GanttScheduleSpan.isMilestone(item, settings: settings)
                && frozen?.container != true && frozen?.milestone != true
            let changes = item.moves.lazy.filter { $0.from != nil && $0.at <= now && period.contains($0.at) }.count
            let row = Row(id: id, taskID: item.id, origin: item.origin, title: item.title,
                          canOpen: reservations.canInspect(item),
                          original: base, current: current, seconds: spent, estimate: estimate,
                          cumulative: candidate ? Self.total(item, now: now) : .zero,
                          estimatedAtCapture: frozen != nil, outcome: outcome, changes: changes,
                          completed: done, candidate: candidate)
            rows.append(row)
            if candidate { estimates.append(row) }
            if let delta = row.delta {
                comparable += 1
                overSeconds += max(.zero, delta)
                underSeconds += max(.zero, -delta)
            }
        }
        progress.sort(by: WeekReflectionProgress.recentFirst)
        if let targets = preferences.weeklyProjectGoals {
            // A zero-activity project still has a goal. Only the unrestricted
            // review may add empty projects from the authorized directory.
            let full = filter.customer == nil && filter.source == nil && page.selected.isEmpty && !filter.hideUnavailable
            let directory = full ? try ProjectWeeklyGoals.directory(catalog: catalog, scope: page.workScope,
                                                                     matching: targets) : []
            var tasks = visible.filter { item in item.project.map { targets[$0.id] != nil } == true }
            // A local project may exist only through a cancelled task. Keep
            // its goal in an unfiltered review without counting the task.
            if full {
                tasks += scoped.filter { item in
                    item.origin != .omniFocus && !item.status.countsAsWork &&
                    item.project.map { targets[$0.id] != nil } == true
                }
            }
            weeklyGoals = try ProjectWeeklyGoals(items: tasks, preferences: preferences, catalog: catalog,
                groups: reservations, start: start, now: now, directory: directory).rows
        }
        projects = groups.values.sorted {
            if $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
            return $0.id < $1.id
        }
        rows.sort {
            if ($0.original != nil) != ($1.original != nil) { return $0.original != nil }
            if $0.original?.day != $1.original?.day {
                return ($0.original?.day ?? PlanPolicy.weekDays) < ($1.original?.day ?? PlanPolicy.weekDays)
            }
            return $0.id.uuidString < $1.id.uuidString
        }
        estimates.sort {
            let left = $0.delta.map(abs) ?? Int.min, right = $1.delta.map(abs) ?? Int.min
            return left == right ? $0.id.uuidString < $1.id.uuidString : left > right
        }
        trend = try Self.points(visible, through: start, cutoff: cutoff, calendar: period.calendar, history: history)
        if let lead = estimates.first(where: { ($0.delta ?? .zero) > .zero }),
           let item = visible.first(where: { $0.reviewIdentity == lead.id }) {
            let samples = try WeekEstimateHistory(items: visible, catalog: catalog, before: cutoff,
                                                   settings: settings, localParents: parents, history: eligible)
            if let value = try samples.forecast(for: item), value.suggestedMinutes != nil {
                forecast = (lead.id, value)
            }
        }
    }

    private static func total(_ item: PlanItem, now: Date) -> Int {
        guard let log = item.workLog else { return item.actualSeconds }
        return log.undatedSeconds + log.seconds(in: DateInterval(start: PlanPolicy.earliest, end: now))
    }

    private static func points(_ visible: [PlanItem], through start: Date, cutoff: Date,
                               calendar: Calendar, history: WeekBaselineArchive.History) throws -> [Point] {
        let allowed = Dictionary(uniqueKeysWithValues: visible.map { ($0.reviewIdentity, $0.origin) })
        let logs = visible.compactMap { item in item.workLog.map { (item.reviewIdentity, $0) } }
        return try (0..<WeekHistory.length).reversed().compactMap { offset in
            try Task.checkCancellation()
            guard let date = calendar.date(byAdding: .weekOfYear, value: -offset, to: start),
                  let end = calendar.date(byAdding: .weekOfYear, value: WeekPolicy.next, to: date),
                  date >= PlanPolicy.earliest else { return nil }
            let interval = DateInterval(start: date, end: min(cutoff, end))
            let saved = history.baseline(for: date, calendar: calendar)
            var recorded = Set<UUID>(), spent = Int.zero
            for (id, log) in logs {
                try Task.checkCancellation()
                let seconds = log.seconds(in: interval)
                if seconds > .zero { recorded.insert(id); spent += seconds }
            }
            var duration = Int.zero, missing = Int.zero, unlogged = Int.zero, matched = false
            for entry in saved?.entries ?? [] where allowed[entry.id] == entry.origin {
                matched = true
                if let minutes = entry.minutes {
                    duration += minutes
                    if !recorded.contains(entry.id) { unlogged += 1 }
                }
                else if !entry.container && !entry.milestone { missing += 1 }
            }
            return Point(start: date, minutes: matched ? duration : nil, missing: missing,
                         unlogged: unlogged, seconds: spent, closed: cutoff >= end)
        }
    }
}
