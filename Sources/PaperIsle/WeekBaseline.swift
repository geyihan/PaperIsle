import Foundation
import IsleCore
import OSLog

/// Keep the first observed reservations separately from the user's editable review.
enum WeekBaselinePolicy: LocalArchivePolicy {
    static let file = "week-baselines.json"
    static let automaticSchema = 1, schema = 2
    static let requiresPrivateMode = true
    static let maxBytes = 48 * 1_024 * 1_024
    static let maxWeeks = WeekHistory.length
    static let includingUpcoming = maxWeeks + WeekPolicy.next
    static let minimumWeeks = 1
    static let maxZoneBytes = 128
    static let maxParts = PlanWorkPolicy.maxSpans
    static let unavailable = Problem("原计划记录暂不可用，已保留原文件。本次按当前排期复盘。")
    static let stale = Problem("周计划记录已变化，请刷新复盘。")
    static let confirmationRange = Problem("仅可确认本周或下周的计划。")
    static let emptyPlan = Problem("所选周没有可确认的排期。请先安排计划内任务。")
    static let confirmed = Problem("该周计划已确认，无法再次确认。")
    static let confirmationStale = Problem("排期、资料或日期已变化，请重新核对整周计划。")
}

struct WeekBaseline: Codable, Equatable, Sendable {
    private typealias Policy = WeekBaselinePolicy
    struct Identity: Hashable, Sendable {
        let execution: UUID
        let origin: PlanOrigin

        init(_ item: PlanItem) {
            execution = item.reviewIdentity
            origin = item.origin
        }

        init(_ entry: Entry) {
            execution = entry.id
            origin = entry.origin
        }
    }
    struct Part: Codable, Equatable, Sendable {
        let id: UUID
        let day: Int
        let clock: PlanClock
        let minutes: Int
    }

    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let origin: PlanOrigin
        let estimate: Int?
        let day: Int
        let clock: PlanClock?
        let parts: [Part]
        let container: Bool
        let milestone: Bool

        /// Never add the first-part mirror, a default block or a parent roll-up.
        var minutes: Int? {
            guard !container, !milestone else { return nil }
            return parts.isEmpty ? estimate : parts.reduce(.zero) { $0 + $1.minutes }
        }

        static func reservation(_ item: PlanItem, in period: ReportPeriod, catalog: OmniCatalog?,
                                settings: PlanCapacitySettings, container: Bool) throws -> Self? {
            func offset(_ day: Date) throws -> Int {
                guard let index = period.calendar.dateComponents([.day], from: period.start,
                                    to: period.calendar.startOfDay(for: day)).day,
                      (0..<PlanPolicy.weekDays).contains(index) else { throw WeekBaselinePolicy.unavailable }
                return index
            }
            let day: Int
            let clock: PlanClock?
            var parts = [Part]()
            if let split = item.scheduleParts {
                guard !split.isEmpty, split.count <= PlanSchedulePart.maximumCount else { throw PlanPolicy.invalid }
                for part in split where period.contains(part.day) {
                    parts.append(.init(id: part.id, day: try offset(part.day), clock: part.clock, minutes: part.minutes))
                }
                guard let first = parts.first else { return nil }
                day = first.day
                clock = first.clock
            } else {
                guard let date = item.planned, period.contains(date) else { return nil }
                day = try offset(date)
                clock = DayTimelineLayout.resolvedClock(for: item, on: date, catalog: catalog, calendar: period.calendar)
            }
            return Entry(id: item.reviewIdentity, origin: item.origin,
                         estimate: PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog),
                         day: day, clock: clock, parts: parts, container: container,
                         milestone: GanttScheduleSpan.isMilestone(item, settings: settings))
        }

        func validate() throws {
            guard (0..<PlanPolicy.weekDays).contains(day), parts.count <= PlanSchedulePart.maximumCount,
                  estimate.map(PlanCapacitySettings.estimatedRange.contains) ?? true else { throw Policy.unavailable }
            try clock?.validate()
            guard let first = parts.first else { return }
            guard first.day == day, first.clock == clock, !milestone, origin != .omniFocus else {
                throw Policy.unavailable
            }
            var seen = Set<UUID>(), end = Int.zero, total = Int.zero
            for part in parts {
                try part.clock.validate()
                guard seen.insert(part.id).inserted, (0..<PlanPolicy.weekDays).contains(part.day),
                      PlanSchedulePart.minutesRange.contains(part.minutes),
                      part.clock.totalMinutes <= PlanClock.minutesPerDay - part.minutes else { throw Policy.unavailable }
                let start = part.day * PlanClock.minutesPerDay + part.clock.totalMinutes
                guard start >= end else { throw Policy.unavailable }
                end = start + part.minutes
                total += part.minutes
            }
            if let estimate, total > estimate { throw Policy.unavailable }
        }
    }

    let week: String
    let capturedAt: Date
    let zone: String
    var entries: [Entry]
    // The outer fields always describe the effective plan. The retained
    // observation is evidence for estimates only, never a second reservation.
    struct Observation: Codable, Equatable, Sendable {
        let capturedAt: Date
        let zone: String
        var entries: [Entry]
    }

    struct Confirmation: Codable, Equatable, Sendable {
        let preparedAt: Date
        var automatic: Observation?
        var clearedRemotePlan: Bool?
    }

    var confirmation: Confirmation?
    var isConfirmed: Bool { confirmation != nil }
    var observation: Observation { .init(capturedAt: capturedAt, zone: zone, entries: entries) }
    var firstCapturedAt: Date { confirmation?.automatic?.capturedAt ?? capturedAt }
    var confirmedInAdvance: Bool {
        guard isConfirmed, let current = try? period(at: capturedAt, zone: zone) else { return false }
        return week == WeekPolicy.key(current.end, calendar: current.calendar)
    }

    mutating func clearRemote() {
        entries.removeAll { $0.origin == .omniFocus }
        confirmation?.automatic?.entries.removeAll { $0.origin == .omniFocus }
        if confirmation?.automatic?.entries.isEmpty == true { confirmation?.automatic = nil }
        if entries.isEmpty { confirmation?.clearedRemotePlan = true }
    }

    /// A group with only followers still owns its reservation. Suppress the
    /// container's time only when a child has its own independent schedule.
    struct Groups {
        private let local: Set<UUID>
        private let remote: Set<String>
        private let access: OmniCompletionAccess
        private let statuses: [String: OmniCatalog.ProjectStatus]
        private let hasDirectory: Bool

        init(items: [PlanItem], catalog: OmniCatalog?) {
            let restrictions = OmniCompletionAccess(enabled: false, catalog: catalog)
            access = restrictions
            hasDirectory = catalog != nil
            statuses = PlanTimeModel.projectStatusMap(catalog: catalog)
            let scheduled = items.lazy.filter { !$0.missing && $0.status.countsAsWork && $0.planned != nil }
            local = Set(scheduled.compactMap(\.localParentID))
            remote = Set(scheduled.compactMap { item -> String? in
                guard let child = item.remoteID, let parent = catalog?.parents[child],
                      restrictions.isHistorical(child) == restrictions.isHistorical(parent) else { return nil }
                return parent
            })
        }

        // The offline directory may restrict a stored copy, never grant
        // additional project access, schedules, estimates or write permission.
        func historical(_ id: String) -> Bool {
            access.isHistorical(id) || TaskLinkPolicy.isOccurrenceID(id)
        }

        func closed(_ item: PlanItem) -> Bool {
            item.remoteID != nil && item.project.flatMap { statuses[$0.id] } == .done
        }

        func includes(_ item: PlanItem) -> Bool {
            guard let remote = item.remoteID else { return true }
            guard item.project.flatMap({ statuses[$0.id] }) != .dropped else { return false }
            return item.status == .done || (!historical(remote) && !closed(item))
        }

        func canInspect(_ item: PlanItem) -> Bool {
            guard let remote = item.remoteID else { return true }
            return hasDirectory && !historical(remote) && !closed(item)
        }

        func suppressesMinutes(_ item: PlanItem) -> Bool {
            local.contains(item.id) || item.remoteID.map(remote.contains) == true
        }
    }

    static func capture(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
                        period: ReportPeriod, constraintCatalog: OmniCatalog? = nil) throws -> Self {
        guard period.contains(period.now) else { throw Policy.unavailable }
        let entries = try reservations(items: items, preferences: preferences, catalog: catalog,
                                       period: period, constraintCatalog: constraintCatalog)
        let snapshot = Self(week: WeekPolicy.key(period.start, calendar: period.calendar), capturedAt: period.now,
                            zone: period.calendar.timeZone.identifier, entries: entries)
        try snapshot.validate()
        return snapshot
    }

    static func reservations(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
                             period: ReportPeriod, constraintCatalog: OmniCatalog?) throws -> [Entry] {
        guard period.unit == .week, items.count <= PlanPolicy.maxItems else { throw Policy.unavailable }
        let constraints = catalog ?? constraintCatalog
        try constraints?.validate(items: items)
        try WeekIdentities.validate(items)
        for item in items {
            try Task.checkCancellation()
            try item.validate()
        }
        let work = try preferences.workScope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        let groups = Groups(items: items, catalog: constraints)
        var entries = [Entry]()
        for item in items where !item.missing && item.status.countsAsWork && !item.extra && work.includes(item) {
            try Task.checkCancellation()
            guard groups.includes(item) else { continue }
            guard let entry = try Entry.reservation(item, in: period, catalog: catalog,
                                                    settings: preferences.effectiveCapacity,
                                                    container: groups.suppressesMinutes(item))
            else { continue }
            entries.append(entry)
        }
        return entries
    }

    private func period(at capturedAt: Date, zone: String) throws -> ReportPeriod {
        try PlanPolicy.validateDate(capturedAt)
        guard !zone.isEmpty, zone.utf8.count <= Policy.maxZoneBytes,
              let tz = TimeZone(identifier: zone) else { throw Policy.unavailable }
        return try ReportPeriod(unit: .week, focus: capturedAt, now: capturedAt, zone: tz)
    }

    func validate() throws {
        let current = try period(at: capturedAt, zone: zone)
        let currentKey = WeekPolicy.key(current.start, calendar: current.calendar)
        if let confirmation {
            try PlanPolicy.validateDate(confirmation.preparedAt)
            guard current.contains(confirmation.preparedAt), confirmation.preparedAt <= capturedAt,
                  week == currentKey || week == WeekPolicy.key(current.end, calendar: current.calendar)
            else { throw Policy.unavailable }
            if entries.isEmpty {
                // A confirmed week can be emptied only by removal of remote copies.
                // Earlier local observations must still protect their original estimates.
                guard confirmation.clearedRemotePlan == true,
                      confirmation.automatic?.entries.contains(where: { $0.origin == .omniFocus }) != true
                else { throw Policy.unavailable }
            } else if confirmation.clearedRemotePlan != nil { throw Policy.unavailable }
            if let original = confirmation.automatic {
                let prior = try period(at: original.capturedAt, zone: original.zone)
                guard original.capturedAt <= confirmation.preparedAt, !original.entries.isEmpty,
                      week == WeekPolicy.key(prior.start, calendar: prior.calendar)
                else { throw Policy.unavailable }
                try validate(original.entries)
            }
        } else if week != currentKey { throw Policy.unavailable }
        try validate(entries)
    }

    private func validate(_ entries: [Entry]) throws {
        guard entries.count <= PlanPolicy.maxItems else { throw Policy.unavailable }
        var seen = Set<UUID>(), remaining = Policy.maxParts
        for entry in entries {
            try Task.checkCancellation()
            guard seen.insert(entry.id).inserted, entry.parts.count <= remaining else { throw Policy.unavailable }
            remaining -= entry.parts.count
            try entry.validate()
        }
    }
}
