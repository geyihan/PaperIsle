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
            guard schema == Policy.schema, weeks.count <= Policy.maxWeeks else { throw Policy.unavailable }
            var previous: String?
            for saved in weeks {
                guard !saved.entries.isEmpty else { throw Policy.unavailable }
                try saved.validate()
                if let previous, previous >= saved.week { throw Policy.unavailable }
                previous = saved.week
            }
        }

        func baseline(for start: Date, calendar: Calendar = PlanPolicy.calendar) -> WeekBaseline? {
            let key = WeekPolicy.key(start, calendar: calendar)
            return weeks.first { $0.week == key }
        }

        func firstEntries(through end: Date) -> [WeekBaseline.Identity: WeekBaseline.Entry] {
            var first = [WeekBaseline.Identity: WeekBaseline.Entry]()
            for week in weeks where week.capturedAt <= end {
                for entry in week.entries {
                    let key = WeekBaseline.Identity(entry)
                    if first[key] == nil { first[key] = entry }
                }
            }
            return first
        }
    }

    struct Snapshot: Sendable {
        let history: History
        fileprivate let bytes: Data?
        var weeks: [WeekBaseline] { history.weeks }
        var isEmpty: Bool { bytes == nil }
    }

    func read() throws -> Snapshot {
        try read(from: File(home: home))
    }

    private func read(from file: File) throws -> Snapshot {
        guard let bytes = try file.read() else { return Snapshot(history: .init(), bytes: nil) }
        do {
            let history = try JSONDecoder().decode(History.self, from: bytes)
            try history.validate()
            return Snapshot(history: history, bytes: bytes)
        } catch is CancellationError { throw CancellationError() }
        catch { throw Policy.unavailable }
    }

    func check(_ snapshot: Snapshot) throws {
        guard try File(home: home).read() == snapshot.bytes else { throw Policy.stale }
    }

    private func replace(_ history: History, previous: Snapshot, file: File) throws {
        try history.validate()
        var trimmed = history
        var bytes = try JSONEncoder().encode(trimmed)
        while bytes.count > Policy.maxBytes {
            try Task.checkCancellation()
            guard trimmed.weeks.count > Policy.minimumWeeks else { throw Policy.unavailable }
            trimmed.weeks.removeFirst()
            bytes = try JSONEncoder().encode(trimmed)
        }
        try file.replaceLocked(bytes, replacing: previous.bytes)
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
            guard entry.week == key, entry.capturedAt == period.now else { throw Policy.stale }
            guard !entry.entries.isEmpty else { return false }
            // Do not evict a newer week on an accidental backwards clock change.
            if let last = current.weeks.last, last.week > entry.week { throw Policy.stale }
            var history = current.history
            history.weeks = Array((current.weeks + [entry]).suffix(Policy.maxWeeks))
            try verify()
            try replace(history, previous: current, file: file)
            PlanArchivePolicy.log.info("Weekly baseline captured, reservations=\(entry.entries.count)")
            return true
        }
        guard let lockedPlan else { return try file.exclusively { try save() } }
        // A replaced home can have identical plan bytes but a different lock.
        let held = try lockedPlan.directoryID(), opened = try file.directoryID()
        guard held.device == opened.device, held.inode == opened.inode else { throw Policy.stale }
        return try save()
    }

    func clearRemote(checking verify: () throws -> Void) throws {
        let file = try File(home: home)
        try file.exclusively {
            try verify()
            let before = try read(from: file)
            var next = before.history
            for index in next.weeks.indices {
                next.weeks[index].entries.removeAll { $0.origin == .omniFocus }
            }
            next.weeks.removeAll { $0.entries.isEmpty }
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
