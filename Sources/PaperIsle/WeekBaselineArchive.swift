import Foundation
import IsleCore
import OSLog

/// The plan archive and these observations share a directory lease. A failed
/// observation never prevents a plan edit and never replaces unreadable bytes.
struct WeekBaselineArchive: Sendable {
    typealias Policy = WeekBaselinePolicy
    private typealias File = LocalArchiveFile<Policy>
    let home: URL

    struct History: Codable, Equatable, Sendable {
        var schema = Policy.schema
        var weeks = [WeekBaseline]()

        func validate() throws {
            guard schema == Policy.schema || schema == Policy.automaticSchema,
                  weeks.count <= Policy.includingUpcoming,
                  weeks.count <= Policy.maxWeeks || weeks.last?.confirmedInAdvance == true
            else { throw Policy.unavailable }
            var previous: String?
            for saved in weeks {
                guard !saved.entries.isEmpty || saved.confirmation?.clearedRemotePlan == true,
                      !saved.isConfirmed || schema == Policy.schema else { throw Policy.unavailable }
                try saved.validate()
                if let previous, previous >= saved.week { throw Policy.unavailable }
                previous = saved.week
            }
        }

        func baseline(for start: Date, calendar: Calendar = PlanPolicy.calendar) -> WeekBaseline? {
            let key = WeekPolicy.key(start, calendar: calendar)
            return weeks.first { $0.week == key }
        }

        /// Completion windows are half-open even when the report spans a
        /// time-zone change. Only strip evidence at or after the cutoff.
        func prior(to end: Date) -> Self {
            Self(schema: schema, weeks: weeks.compactMap { week in
                if week.capturedAt < end { return week }
                guard let first = week.confirmation?.automatic, first.capturedAt < end else { return nil }
                return WeekBaseline(week: week.week, capturedAt: first.capturedAt,
                                    zone: first.zone, entries: first.entries)
            })
        }

        func firstEntries(through end: Date) -> [WeekBaseline.Identity: WeekBaseline.Entry] {
            var first = [WeekBaseline.Identity: WeekBaseline.Entry]()
            // A task may have been confirmed for next week before it was
            // scheduled for this week. Compare observation instants, not keys.
            // Stable sorting keeps the automatic version first on a tie.
            var observations = [WeekBaseline.Observation]()
            for week in weeks {
                if let initial = week.confirmation?.automatic, initial.capturedAt <= end { observations.append(initial) }
                if week.capturedAt <= end { observations.append(week.observation) }
            }
            observations.sort { $0.capturedAt < $1.capturedAt }
            for observation in observations {
                for entry in observation.entries {
                    let key = WeekBaseline.Identity(entry)
                    if first[key] == nil { first[key] = entry }
                }
            }
            return first
        }

        /// An early confirmation may already occupy the following week. It
        /// must not block this week's first capture or evict a week of trends.
        mutating func insert(_ entry: WeekBaseline, current: ReportPeriod) throws {
            let active = WeekPolicy.key(current.start, calendar: current.calendar)
            let upcoming = WeekPolicy.key(current.end, calendar: current.calendar)
            guard entry.week == active || entry.week == upcoming && entry.isConfirmed,
                  !weeks.contains(where: { $0.capturedAt > current.now }),
                  weeks.last.map({ $0.week <= active || ($0.week == upcoming && $0.confirmedInAdvance) }) ?? true
            else { throw Policy.stale }
            if let index = weeks.firstIndex(where: { $0.week == entry.week }) {
                guard entry.isConfirmed, !weeks[index].isConfirmed else { throw Policy.confirmed }
                weeks[index] = entry
            } else {
                weeks.append(entry)
                weeks.sort { $0.week < $1.week }
            }
            if entry.isConfirmed { schema = Policy.schema }
            let limit = weeks.last?.week == upcoming ? Policy.includingUpcoming : Policy.maxWeeks
            if weeks.count > limit { weeks.removeFirst(weeks.count - limit) }
        }
    }

    struct Snapshot: Sendable {
        let history: History
        fileprivate let bytes: Data?
        fileprivate let directory: LocalArchiveFile<Policy>.DirectoryID
        var weeks: [WeekBaseline] { history.weeks }
        var isEmpty: Bool { bytes == nil }
    }

    func read() throws -> Snapshot {
        try read(from: File(home: home))
    }

    private func read(from file: File) throws -> Snapshot {
        let directory = try file.directoryID()
        guard let bytes = try file.read() else {
            return Snapshot(history: .init(schema: Policy.automaticSchema), bytes: nil, directory: directory)
        }
        do {
            let history = try JSONDecoder().decode(History.self, from: bytes)
            try history.validate()
            return Snapshot(history: history, bytes: bytes, directory: directory)
        } catch is CancellationError { throw CancellationError() }
        catch { throw Policy.unavailable }
    }

    func check(_ snapshot: Snapshot) throws {
        let file = try File(home: home)
        guard try file.directoryID() == snapshot.directory, try file.read() == snapshot.bytes else { throw Policy.stale }
    }

    private func replace(_ history: History, previous: Snapshot, file: File,
                         protecting current: String? = nil, verify: (() throws -> Void)? = nil) throws {
        try history.validate()
        var trimmed = history
        var bytes = try JSONEncoder().encode(trimmed)
        while bytes.count > Policy.maxBytes {
            try Task.checkCancellation()
            guard trimmed.weeks.count > Policy.minimumWeeks else { throw Policy.unavailable }
            if let current, let first = trimmed.weeks.first, first.week >= current { throw Policy.unavailable }
            trimmed.weeks.removeFirst()
            bytes = try JSONEncoder().encode(trimmed)
        }
        try file.replaceLocked(bytes, replacing: previous.bytes, validateBeforeRename: verify)
    }

    /// When called from commitLocked the caller already owns the shared lock.
    func record(period: ReportPeriod, lockedPlan: LocalArchiveFile<PlanArchivePolicy>? = nil, verify: () throws -> Void,
                build: () throws -> WeekBaseline) throws -> Bool {
        let file = try File(home: home)
        func save() throws -> Bool {
            try verify()
            let current = try read(from: file)
            let key = WeekPolicy.key(period.start, calendar: period.calendar)
            if current.weeks.contains(where: { $0.week == key }) { return true }
            let entry = try build()
            guard entry.week == key, !entry.isConfirmed, entry.capturedAt == period.now else { throw Policy.stale }
            guard !entry.entries.isEmpty else { return false }
            var history = current.history
            try history.insert(entry, current: period)
            try verify()
            try replace(history, previous: current, file: file, protecting: key)
            PlanArchivePolicy.log.info("Weekly baseline captured, reservations=\(entry.entries.count)")
            return true
        }
        guard let lockedPlan else { return try file.exclusively { try save() } }
        // A replaced home can have identical plan bytes but a different lock.
        let held = try lockedPlan.directoryID(), opened = try file.directoryID()
        guard held.device == opened.device, held.inode == opened.inode else { throw Policy.stale }
        return try save()
    }

    func confirm(_ entry: WeekBaseline, current: ReportPeriod, preview: Snapshot,
                 verify: @escaping () throws -> Void) throws {
        let file = try File(home: home)
        try file.exclusively {
            try verify()
            guard try file.directoryID() == preview.directory, try file.read() == preview.bytes,
                  entry.capturedAt == current.now, let confirmation = entry.confirmation,
                  !entry.entries.isEmpty else { throw Policy.confirmationStale }
            let previous = preview.weeks.first { $0.week == entry.week }
            guard previous?.isConfirmed != true else { throw Policy.confirmed }
            guard confirmation.automatic == previous.map({ $0.observation }) else { throw Policy.stale }
            var next = preview.history
            try next.insert(entry, current: current)
            try replace(next, previous: preview, file: file,
                        protecting: WeekPolicy.key(current.start, calendar: current.calendar), verify: verify)
            PlanArchivePolicy.log.info("Weekly plan confirmed, reservations=\(entry.entries.count)")
        }
    }

    func clearRemote(checking verify: () throws -> Void) throws {
        let file = try File(home: home)
        try file.exclusively {
            try verify()
            let before = try read(from: file)
            var next = before.history
            for index in next.weeks.indices {
                next.weeks[index].clearRemote()
            }
            // Keep the confirmation timestamp even if all its entries were
            // removed. Clearing a source cannot reopen a confirmed week.
            next.weeks.removeAll { $0.entries.isEmpty && !$0.isConfirmed }
            guard next != before.history else { return }
            try replace(next, previous: before, file: file)
        }
    }
}

/// Only the application's live store opts in. A read-only helper, exporter or
/// offline test opening a plan must not silently turn a past week into a baseline.
@MainActor final class WeekBaselineRecorder {
    private let clock: @MainActor () -> Date
    private let useCatalog: @MainActor () -> Bool
    private var observed: String?
    private struct Empty: Equatable {
        let week: String
        let zone: TimeZone
        let catalog: Bool
        let version: UUID
    }
    private var empty: Empty?

    init(clock: @escaping @MainActor () -> Date, useCatalog: @escaping @MainActor () -> Bool) {
        self.clock = clock
        self.useCatalog = useCatalog
    }

    func now(omniEnabled: Bool) throws -> Date {
        guard !omniEnabled || useCatalog() else { throw WeekBaselinePolicy.confirmationStale }
        return clock()
    }

    func invalidate() {
        observed = nil
        empty = nil
    }

    func capture(_ store: PlanStore, lockedPlan: LocalArchiveFile<PlanArchivePolicy>? = nil) {
        guard store.issue == nil, !store.items.isEmpty else { return }
        do {
            let now = clock()
            let period = try ReportPeriod(unit: .week, focus: now, now: now)
            let key = WeekPolicy.key(period.start, calendar: period.calendar)
            guard key != observed else { return }
            let revision = Empty(week: key, zone: period.calendar.timeZone, catalog: useCatalog(), version: store.generation)
            guard revision != empty else { return }
            guard store.items.contains(where: { item in
                !item.missing && !item.extra && item.status.countsAsWork &&
                (period.contains(item.planned) || item.scheduleParts?.contains { period.contains($0.day) } == true)
            }) else { empty = revision; return }
            let archive = WeekBaselineArchive(home: store.reportHome)
            let saved = try archive.record(period: period, lockedPlan: lockedPlan, verify: store.reviewRevisionCheck()) {
                try WeekBaseline.capture(items: store.items, preferences: store.preferences,
                                         catalog: revision.catalog ? store.catalog : nil, period: period,
                                         constraintCatalog: store.catalog)
            }
            if saved { observed = key }
            empty = saved ? nil : revision
        } catch is CancellationError { return }
        catch { PlanArchivePolicy.log.error("Weekly baseline unavailable, plan data retained") }
    }
}
