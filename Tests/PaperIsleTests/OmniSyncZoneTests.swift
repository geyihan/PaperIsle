import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("跨时区完整同步保护本机排期", .serialized)
struct OmniSyncZoneTests {
    private enum Sample {
        static let task = "daily", history = "daily.1", title = "盘点", reason = "本机改期"
        static let hour = 3_600
        static let shifts = [-hour, hour]
        static let clock = PlanClock(hour: 9, minute: 15)
        static let day = PlanPolicy.calendar.startOfDay(for: OmniActionFixture.start)
        static let instant = day.addingTimeInterval(TimeInterval(12 * hour))
        static let later = instant.addingTimeInterval(TimeInterval(hour))
        static let next = PlanPolicy.calendar.date(byAdding: .day, value: 1, to: instant)
        static let localDays = 2
    }

    private struct PriorArchive: Encodable {
        let schema: Int
        let items: [PlanItem]
        let preferences = PlanPreferences()
        let weeks = [WeekSnapshot]()
        let projectDocuments = [String: [EntryKey]]()
        let catalog: OmniCatalog
        let lastSync = Sample.instant
    }

    private func snapshot(_ instant: Date?, advance: Bool = false) -> OmniSnapshot {
        let ids = advance ? [Sample.task, Sample.history] : [Sample.task]
        let records = ids.map { id in
            let past = id == Sample.history
            return OmniPlanRecord(id: id, title: Sample.title, project: nil, tags: [],
                                  planned: past ? Sample.instant : instant, due: nil,
                                  completed: past ? Sample.instant : nil, status: past ? .completed : .open)
        }
        let states = Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, OmniCatalog.CompletionState(repeating: true, past: id == Sample.history, modified: nil))
        })
        var dates = [String: Date]()
        for row in records { dates[row.id] = row.planned }
        return OmniSnapshot(items: records, catalog: OmniCatalog(
            folders: [], projects: [], taskIDs: ids, parents: [:], tags: [], plannedDates: dates,
            displayOnly: [], completionStates: states, capabilities: .init(planned: true)))
    }

    private enum Schedule { case untouched, moved, cleared, returned }

    // Seed the other zone's saved midnight without changing process-wide
    // settings or depending on the machine that runs the tests.
    private func read(_ schedule: Schedule, shift: Int, incoming: OmniSnapshot) async throws
        -> (prior: PlanItem, active: PlanItem, history: PlanItem?, changes: OmniSyncChanges) {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        var previous = PlanPolicy.calendar
        let offset = TimeZone.current.secondsFromGMT(for: Sample.instant)
        previous.timeZone = try #require(TimeZone(secondsFromGMT: offset + shift))
        let baseline = previous.startOfDay(for: Sample.instant)
        let moved = try #require(previous.date(byAdding: .day, value: Sample.localDays, to: baseline))
        try #require(baseline != Sample.day)
        var item = PlanItem(title: Sample.title, origin: .omniFocus, planned: baseline, original: baseline,
                            remoteID: Sample.task, remotePlan: baseline, plannedClock: Sample.clock)
        if schedule != .untouched {
            item.planned = schedule == .cleared ? nil : moved
            if item.planned == nil { item.plannedClock = nil }
            item.moves = [.init(from: baseline, to: item.planned, reason: Sample.reason, at: Sample.instant)]
            if schedule == .returned {
                item.moves.append(.init(from: moved, to: baseline, reason: Sample.reason, at: Sample.instant))
                item.planned = baseline
            }
        }
        let schema = item.hasScheduledFields ? PlanArchivePolicy.syncedScheduledSchema : PlanArchivePolicy.schema
        let archive = PriorArchive(schema: schema, items: [item], catalog: snapshot(Sample.instant).catalog)
        try JSONEncoder().encode(archive).write(to: home.appending(path: PlanArchivePolicy.file), options: .atomic)
        let store = PlanStore(home: home)
        try #require(store.issue == nil && store.items == [item])
        try store.mergeSnapshot(incoming, links: [], at: Sample.later)
        await store.syncActivity.waitForComparison()
        let changes = try #require(store.syncActivity.state.latest?.changes)
        let current = store.items
        try store.mergeSnapshot(incoming, links: [], at: Sample.later)
        #expect(store.items == current && PlanStore(home: home).items == current)
        await store.syncActivity.waitForComparison()
        #expect(store.syncActivity.state.latest?.changes.rows.isEmpty == true)
        let active = try #require(current.first { $0.remoteID == Sample.task })
        return (item, active, current.first { $0.remoteID == Sample.history }, changes)
    }

    @Test(arguments: Sample.shifts)
    func sameHostDayKeepsOverridesAndWallTime(shift: Int) async throws {
        for schedule in [Schedule.cleared, .moved] {
            for instant in [Sample.instant, Sample.later] {
                let result = try await read(schedule, shift: shift, incoming: snapshot(instant))
                var expected = result.prior
                expected.remotePlan = Sample.day
                #expect(result.active == expected)
                #expect(result.changes.rows.isEmpty == (instant == Sample.instant))
                let conflict = result.changes.rows.contains(where: \.scheduleConflict)
                #expect(!conflict)
            }
        }
        let result = try await read(.untouched, shift: shift, incoming: snapshot(Sample.instant))
        #expect(result.active.planned == Sample.day && result.active.remotePlan == Sample.day)
        #expect(result.active.original == Sample.day && result.active.moves.isEmpty)
        #expect(result.active.plannedClock == Sample.clock && result.changes.rows.isEmpty)
    }

    @Test func sameDisplayedDayDoesNotRewriteExistingHistory() async throws {
        let result = try await read(.returned, shift: -Sample.hour, incoming: snapshot(Sample.instant))
        #expect(result.active == result.prior && result.changes.rows.isEmpty)
    }

    @Test func newExternalDayMatchesTheLocalDayAfterTravel() async throws {
        let next = try #require(Sample.next)
        let aligned = try await read(.moved, shift: Sample.hour, incoming: snapshot(next))
        let calendar = PlanPolicy.calendar
        let local = try #require(aligned.prior.planned)
        try #require(calendar.isDate(local, inSameDayAs: next))
        // A terminal move from the previous zone may be 23:00 here. Keep its
        // exact timestamp and chain while advancing the host's midnight.
        #expect(aligned.active.remotePlan == calendar.startOfDay(for: next))
        #expect(aligned.active.planned == local && aligned.active.plannedClock == Sample.clock)
        #expect(aligned.active.moves == aligned.prior.moves)
        #expect(aligned.changes.rows.first?.scheduleConflict == false)
    }

    @Test func actualDateChangesAndAdvancingSeriesStillApply() async throws {
        let next = try #require(Sample.next)
        let changed = try await read(.moved, shift: -Sample.hour, incoming: snapshot(next))
        let local = try #require(changed.prior.planned)
        try #require(!PlanPolicy.calendar.isDate(local, inSameDayAs: next))
        #expect(changed.active.planned == PlanPolicy.calendar.startOfDay(for: next))
        #expect(changed.active.planned == changed.active.remotePlan && changed.active.plannedClock == Sample.clock)
        #expect(changed.changes.rows.first?.scheduleConflict == false)
        let cleared = try await read(.moved, shift: Sample.hour, incoming: snapshot(nil))
        #expect(cleared.active.planned == nil && cleared.active.plannedClock == nil)
        let advanced = try await read(.moved, shift: Sample.hour, incoming: snapshot(Sample.later, advance: true))
        #expect(advanced.active.reviewIdentity != advanced.prior.reviewIdentity)
        #expect(advanced.active.planned == Sample.day && advanced.active.plannedClock == nil)
        #expect(advanced.history?.planned == advanced.prior.planned && advanced.history?.plannedClock == Sample.clock)
        let conflict = advanced.changes.rows.contains(where: \.scheduleConflict)
        #expect(!conflict)
    }
}
