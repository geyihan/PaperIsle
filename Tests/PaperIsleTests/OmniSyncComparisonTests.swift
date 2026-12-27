import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 本机覆盖与同步副本对照")
struct OmniSyncComparisonTests {
    private typealias Comparison = OmniSyncComparison
    private enum Sample {
        static let day = PlanPolicy.calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 800_000_000))
        static let next = PlanPolicy.calendar.date(byAdding: .day, value: 1, to: day)
        static let clock = PlanClock(hour: 9, minute: 5)
        static let changed = PlanClock(hour: 9, minute: 6)
        static let estimate = 40, shorter = 20
        static let shiftSeconds = 3_600
        static let title = "核对清单", project = "门店交付", note = "未同步的备注"
        static let first = "first", second = "second", history = "first.0", child = "child"
        static let facet = PlanFacet(id: "delivery", path: [project])
    }

    private func task(_ id: String = Sample.first) -> PlanItem {
        PlanItem(title: Sample.title, origin: .omniFocus, planned: Sample.day, remoteID: id,
                 remotePlan: Sample.day, note: Sample.note)
    }

    private func catalog(_ items: [PlanItem], exact: Date? = nil, minutes: Int? = nil,
                         parents: [String: String] = [:]) -> OmniCatalog {
        let ids = items.compactMap(\.remoteID)
        var times = [String: Date](), meta = [String: OmniCatalog.TaskMeta]()
        for item in items {
            guard let id = item.remoteID else { continue }
            if item.remotePlan != nil { times[id] = exact ?? item.remotePlan }
            meta[id] = .init(estimatedMinutes: minutes)
        }
        return OmniCatalog(folders: [], projects: [], taskIDs: ids, parents: parents, tags: [], plannedDates: times,
                           displayOnly: [], taskMeta: meta, capabilities: .init(planned: true))
    }

    @Test func sameCivilDayClockAndEstimateAreEqualAtSharedPrecision() throws {
        var item = task()
        let exact = try #require(Sample.clock.exactDate(on: Sample.day)).addingTimeInterval(15)
        let directory = catalog([item], exact: exact, minutes: Sample.estimate)
        #expect(try Comparison(items: [item], catalog: directory).rows.isEmpty)
        item.plannedClock = Sample.clock
        item.estimatedMinutes = Sample.estimate
        #expect(try Comparison(items: [item], catalog: directory).rows.isEmpty)
        item.planned = Sample.next
        item.plannedClock = Sample.changed
        item.estimatedMinutes = Sample.shorter
        let rows = try Comparison(items: [item], catalog: directory).rows
        let row = try #require(rows.first)
        #expect(row.itemID == item.id && row.id == Sample.first && row.details.count == 3)
        #expect(row.details[1].contains(Sample.clock.label) && row.details[1].contains(Sample.changed.label))
        #expect(row.details[2].contains(String(Sample.estimate)) && row.details[2].contains(String(Sample.shorter)))
        #expect(!String(reflecting: row).contains(Sample.note))
    }

    @Test func mismatchedImportedDaysDoNotInventScheduleDifferencesAfterTravel() throws {
        let next = try #require(Sample.next)
        let instant = try #require(Sample.clock.exactDate(on: next))
        var item = task()
        item.planned = next
        item.plannedClock = Sample.changed
        let directory = catalog([item], exact: instant, minutes: Sample.estimate)
        // The saved external day and the precise remote timestamp disagree.
        #expect(try Comparison(items: [item], catalog: directory).rows.isEmpty)
        item.estimatedMinutes = Sample.shorter
        let rows = try Comparison(items: [item], catalog: directory).rows
        let row = try #require(rows.first)
        #expect(row.summary == "预计时长")
        #expect(row.details.filter { $0.contains("OmniFocus 未知") }.count == 2)

        // Simulate an archive created in a zone with a different midnight.
        var original = PlanPolicy.calendar
        let offset = TimeZone.current.secondsFromGMT(for: instant)
        original.timeZone = try #require(TimeZone(secondsFromGMT: offset - Sample.shiftSeconds))
        let displaced = original.startOfDay(for: instant)
        #expect(displaced != PlanPolicy.calendar.startOfDay(for: displaced))
        item.planned = Sample.day
        item.remotePlan = displaced
        item.estimatedMinutes = nil
        #expect(try Comparison(items: [item], catalog: directory).rows.isEmpty)
        #expect(try Comparison(items: [item], catalog: nil).rows.isEmpty)
        item.planned = displaced
        item.remotePlan = next
        #expect(try Comparison(items: [item], catalog: directory).rows.isEmpty)
        item.estimatedMinutes = Sample.shorter
        let localRows = try Comparison(items: [item], catalog: directory).rows
        let local = try #require(localRows.first)
        #expect(local.summary == "预计时长")
        #expect(local.details.filter { $0.contains("本机 未知") }.count == 2)
    }

    @Test func localClearAndIndependentPlanCompareOnlyAgainstOwnFields() throws {
        var parent = task(), child = task(Sample.child)
        parent.planned = nil
        child.remotePlan = nil
        child.estimatedMinutes = Sample.shorter
        let directory = catalog([parent, child], parents: [Sample.child: Sample.first])
        let rows = try Comparison(items: [parent, child], catalog: directory).rows
        #expect(rows.map(\.id) == [Sample.first, Sample.child])
        #expect(rows.first?.details.first?.contains("本机 未设置") == true)
        #expect(rows.last?.details.count == 2)
        #expect(rows.last?.details.allSatisfy { $0.contains("OmniFocus 未设置") } == true)
        parent.planned = Sample.day
        child.planned = nil
        child.estimatedMinutes = nil
        #expect(try Comparison(items: [parent, child], catalog: directory).rows.isEmpty)
    }

    @Test func legacyDayAndUnknownCapabilitiesNeverInventClockOrEstimateDifferences() throws {
        var item = task()
        item.estimatedMinutes = Sample.estimate
        item.plannedClock = Sample.changed
        #expect(try Comparison(items: [item], catalog: nil).rows.isEmpty)
        item.planned = Sample.next
        let legacy = try Comparison(items: [item], catalog: nil)
        let row = try #require(legacy.rows.first)
        #expect(row.summary == "计划日" && row.details.filter { $0.contains("未知") }.count == 2)
        item.remotePlan = nil
        var unsupported = catalog([item], minutes: Sample.estimate)
        unsupported.capabilities = .init(planned: false)
        #expect(try Comparison(items: [item], catalog: unsupported).rows.isEmpty)
    }

    @Test func excludesMissingHistoricalChildrenAndLocalRowsWithoutMergingNames() throws {
        var first = task(), second = task(Sample.second), history = task(Sample.history), child = task(Sample.child)
        first.project = Sample.facet
        first.planned = nil
        second.planned = nil
        history.planned = nil
        child.planned = nil
        let live = [first, second, history, child]
        var missing = task("missing")
        missing.missing = true
        missing.planned = nil
        let ids = live.compactMap(\.remoteID)
        let directory = OmniCatalog(folders: [], projects: [.init(id: Sample.facet.id, name: Sample.project, folderID: nil)],
            taskIDs: ids, parents: [Sample.child: Sample.history], tags: [], plannedDates: catalog(live).plannedDates,
            displayOnly: [], completionStates: Dictionary(uniqueKeysWithValues: ids.map {
                ($0, .init(repeating: $0 == Sample.first, past: $0 == Sample.history, modified: nil))
            }))
        let result = try Comparison(items: live + [missing, PlanItem(title: Sample.title)], catalog: directory)
        #expect(result.rows.map(\.itemID) == [first.id, second.id])
        #expect(try result.search("  " + Sample.title) == result.rows)
        #expect(try result.search(Sample.project).map(\.id) == [Sample.first])
        #expect(try result.search(Sample.note).isEmpty)
        for query in ["x\ny", String(repeating: "词", count: PlannerLayout.filterLimit + 1)] {
            #expect(throws: Problem.self) { try result.search(query) }
        }
    }

    @Test func mixedSnapshotsInvalidFieldsAndCancellationRejectTheEntireComparison() async throws {
        var item = task()
        item.planned = Sample.next
        var collision = task(Sample.second)
        collision.id = item.id
        for invalid in [[item, task()], [item, collision], [task("../")], [task("")]] {
            #expect(throws: Problem.self) { try Comparison(items: invalid, catalog: nil) }
        }
        #expect(throws: Problem.self) { try Comparison(items: [item], catalog: catalog([task(Sample.second)])) }
        item.plannedClock = .init(hour: PlanClock.maxHour + 1, minute: .zero)
        #expect(throws: Problem.self) { try Comparison(items: [item], catalog: nil) }
        item.plannedClock = nil
        item.estimatedMinutes = .zero
        #expect(throws: Problem.self) { try Comparison(items: [item], catalog: nil) }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try Comparison(items: [], catalog: nil)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func fullDirectoryHasNoTruncation() throws {
        let items = (0..<PlanPolicy.maxRemote).map { index in
            var item = task("external\(index)")
            item.planned = nil
            return item
        }
        let result = try Comparison(items: items, catalog: catalog(items))
        #expect(result.rows.count == PlanPolicy.maxRemote && result.rows.last?.itemID == items.last?.id)
        #expect(throws: Problem.self) { try Comparison(items: items + [task()], catalog: nil) }
    }
}
