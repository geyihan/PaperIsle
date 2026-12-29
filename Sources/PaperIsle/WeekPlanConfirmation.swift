import Foundation
import IsleCore
import OSLog

/// Only the summary is presented. Keep both file revisions and the exact
/// whole-week reservations together until the user commits or dismisses.
struct WeekPlanConfirmation: Identifiable, Sendable {
    let id = UUID()
    let start: Date
    let firstCapturedAt: Date?
    let confirmedAt: Date?
    fileprivate let activeStart: Date
    fileprivate let preparedAt: Date
    fileprivate let zone: TimeZone
    fileprivate let version: UUID
    fileprivate let omniEnabled: Bool
    fileprivate let snapshot: WeekBaselineArchive.Snapshot
    fileprivate let entries: [WeekBaseline.Entry]

    var count: Int { entries.count }
    var minutes: Int { entries.reduce(.zero) { $0 + ($1.minutes ?? .zero) } }
    var missing: Int { entries.lazy.filter { !$0.container && !$0.milestone && $0.minutes == nil }.count }
}

extension PlanStore {
    /// Project, tag and source filters affect the view, never the set being
    /// confirmed. An offline directory can restrict access, not add estimates.
    func previewWeekConfirmation(focus: Date, omniEnabled: Bool) throws -> WeekPlanConfirmation {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(focus)
        let version = generation
        try checkRevision(version)
        let now = try weekConfirmationTime(omniEnabled: omniEnabled)
        let active = try ReportPeriod(unit: .week, focus: now, now: now)
        guard focus >= active.start, focus < active.nextEnd else { throw WeekBaselinePolicy.confirmationRange }
        let zone = active.calendar.timeZone
        // ReportPeriod needs an instant inside the interval for date offsets.
        // Persist the real preview and confirmation times, never this anchor.
        let target = active.contains(focus) ? active :
            try ReportPeriod(unit: .week, focus: active.end, now: active.end, zone: zone)
        let archive = WeekBaselineArchive(home: reportHome)
        let snapshot = try archive.read()
        let saved = snapshot.history.baseline(for: target.start, calendar: target.calendar)
        guard !snapshot.weeks.contains(where: { $0.capturedAt > now }) else {
            throw WeekBaselinePolicy.confirmationStale
        }
        let source = omniEnabled ? catalog : nil
        let entries: [WeekBaseline.Entry]
        if let saved, saved.isConfirmed {
            // Do not expose the size or time budget of tasks that have since
            // disappeared, been cancelled or fallen outside the allowed scope.
            let scope = try preferences.workScope.resolve(catalog: source)
            guard !scope.unavailable else { throw PlanWorkScope.unavailable }
            let groups = WeekBaseline.Groups(items: items, catalog: catalog)
            let visible = Set(items.lazy.filter {
                !$0.missing && $0.status.countsAsWork && groups.includes($0) && scope.includes($0)
            }.map { WeekBaseline.Identity($0) })
            entries = saved.entries.filter { visible.contains(WeekBaseline.Identity($0)) }
        } else {
            entries = try WeekBaseline.reservations(items: items, preferences: preferences, catalog: source,
                                                  period: target, constraintCatalog: catalog)
            guard !entries.isEmpty else { throw WeekBaselinePolicy.emptyPlan }
        }
        try archive.check(snapshot)
        try checkRevision(version)
        return WeekPlanConfirmation(start: target.start, firstCapturedAt: saved?.firstCapturedAt,
                                    confirmedAt: saved?.isConfirmed == true ? saved?.capturedAt : nil,
                                    activeStart: active.start, preparedAt: now, zone: zone, version: version,
                                    omniEnabled: omniEnabled, snapshot: snapshot, entries: entries)
    }

    /// Commit only the independent baseline file. Existing hand-written notes,
    /// schedules, calendar links and work records do not participate in the write.
    @discardableResult
    func confirmWeek(_ preview: WeekPlanConfirmation, omniEnabled: Bool) throws -> Date {
        guard preview.confirmedAt == nil else { throw WeekBaselinePolicy.confirmed }
        func check(since timestamp: Date) throws -> ReportPeriod {
            try Task.checkCancellation()
            try checkRevision(preview.version)
            let instant = try weekConfirmationTime(omniEnabled: omniEnabled)
            let active = try ReportPeriod(unit: .week, focus: instant, now: instant)
            guard preview.omniEnabled == omniEnabled, instant >= timestamp,
                  preview.activeStart == active.start, preview.zone == active.calendar.timeZone,
                  preview.start == active.start || preview.start == active.end else {
                throw WeekBaselinePolicy.confirmationStale
            }
            return active
        }
        do {
            let active = try check(since: preview.preparedAt)
            let prior = preview.snapshot.history.baseline(for: preview.start, calendar: active.calendar)
            let entry = WeekBaseline(week: WeekPolicy.key(preview.start, calendar: active.calendar),
                                     capturedAt: active.now, zone: active.calendar.timeZone.identifier,
                                     entries: preview.entries,
                                     confirmation: .init(preparedAt: preview.preparedAt, automatic: prior?.observation))
            try WeekBaselineArchive(home: reportHome).confirm(entry, current: active, preview: preview.snapshot) {
                _ = try check(since: active.now)
            }
            return active.now
        } catch is CancellationError { throw CancellationError() }
        catch {
            PlanArchivePolicy.log.error("Weekly confirmation declined, prior observations retained")
            throw error
        }
    }
}
