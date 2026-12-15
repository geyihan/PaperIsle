import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("OmniFocus 同步详情与本机存档")
struct OmniSyncActivityTests {
    private enum Fixture {
        static let id = "report"
        static let replacementID = "replacement"
        static let monday = "2026-12-28"
        static let original = "检查清单", revised = "交付检查清单", final = "交付验收"
        static let note = "本机备注"
        static let at = Date(timeIntervalSinceReferenceDate: 800_000_000)

        static func snapshot(_ title: String?, status: TaskLinkStatus = .open,
                             remoteID: String = id, planned: Date? = nil) -> OmniSnapshot {
            let items: [OmniPlanRecord] = title.map {
                [.init(id: remoteID, title: $0, project: nil, tags: [], planned: planned, due: nil, completed: nil, status: status)]
            } ?? []
            return .init(items: items, catalog: .init(folders: [], projects: [], taskIDs: items.map(\.id), parents: [:]))
        }
    }

    private func isolated(_ body: (PlanStore, URL) async throws -> Void) async throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: home) }
        try await body(PlanStore(home: home), home)
    }

    @Test func emptyBaselineIsNotAnAdditionUntilTheNextCommit() async throws {
        try await isolated { store, _ in
            let activity = store.syncActivity
            try store.mergeSnapshot(Fixture.snapshot(nil), links: [], at: Fixture.at)
            await activity.waitForComparison()
            #expect(activity.state.latest?.changes.firstRead == true)
            #expect(activity.state.latest?.source == .manual)
            #expect(activity.state.lastChanges == nil)
            try store.mergeSnapshot(Fixture.snapshot(Fixture.original), links: [], at: Fixture.at)
            await activity.waitForComparison()
            #expect(activity.state.lastChanges?.changes.rows.map(\.kind) == [.added])
        }
    }

    @Test func sameTimestampPreservesCommitOrderAndNoOpPreservesLastBatch() async throws {
        try await isolated { store, _ in
            let activity = store.syncActivity
            try store.mergeSnapshot(Fixture.snapshot(Fixture.original), links: [], at: Fixture.at)
            try store.mergeSnapshot(Fixture.snapshot(Fixture.revised), links: [], at: Fixture.at, source: .automatic)
            try store.mergeSnapshot(Fixture.snapshot(Fixture.final), links: [], at: Fixture.at, source: .verification)
            try store.mergeSnapshot(Fixture.snapshot(Fixture.final), links: [], at: Fixture.at, source: .automatic)
            await activity.waitForComparison()
            let summary = try #require(activity.state.lastChanges)
            #expect(summary.source == .verification)
            #expect(summary.changes.rows.map(\.title) == [Fixture.final])
            #expect(summary.changes.rows.first?.previousTitle == Fixture.revised)
            #expect(activity.state.latest?.changes.rows.isEmpty == true)
            #expect(activity.state.latest?.source == .automatic)
            #expect(!activity.state.comparing && !activity.state.comparisonFailed)
            let original = try #require(store.items.first)
            var edited = original
            edited.note = Fixture.note
            try store.save(edited, replacing: original)
            store.reload()
            #expect(activity.state.lastChanges?.id == summary.id)
            try store.mergeSnapshot(Fixture.snapshot(Fixture.final), links: [], at: Fixture.at)
            await activity.waitForComparison()
            #expect(activity.state.lastChanges?.id == summary.id)
            #expect(store.items.first?.note == Fixture.note)
        }
    }

    @Test func onlyCurrentMissingSurvivesRestartAndRecoveredTaskKeepsItsIdentity() async throws {
        try await isolated { store, home in
            try store.mergeSnapshot(Fixture.snapshot(Fixture.original), links: [], at: Fixture.at)
            let original = try #require(store.items.first)
            try store.mergeSnapshot(Fixture.snapshot(nil), links: [], at: Fixture.at)
            await store.syncActivity.waitForComparison()
            #expect(store.syncActivity.state.lastChanges?.changes.rows.map(\.kind) == [.missing])
            let reopened = PlanStore(home: home)
            #expect(reopened.syncActivity.state.latest == nil)
            #expect(reopened.syncActivity.state.lastChanges == nil)
            #expect(try OmniSyncChanges.missing(in: reopened.items).map(\.itemID) == [original.id])
            try reopened.mergeSnapshot(Fixture.snapshot(Fixture.revised, status: .dropped), links: [], at: Fixture.at)
            await reopened.syncActivity.waitForComparison()
            #expect(try OmniSyncChanges.missing(in: reopened.items).isEmpty)
            let restored = try #require(reopened.syncActivity.state.lastChanges?.changes.rows.first)
            #expect(restored.kind == .restored && restored.itemID == original.id)
            #expect(restored.fields.contains(.status) && restored.fields.contains(.title))
            #expect(reopened.items.first?.status == .cancelled)
        }
    }

    @Test("完整同步后从日历移出，重启仍隐藏，同一标识恢复原排期和备注")
    func calendarUsesOnlyLiveRecordsAcrossSyncs() async throws {
        try await isolated { store, home in
            let monday = try WeekPolicy.decode(Fixture.monday)
            let adjusted = try #require(WeekPolicy.calendar.date(byAdding: .day, value: WeekPolicy.next, to: monday))
            let filter = PlanFilter(scope: .week, focus: monday)
            @MainActor func calendar(_ source: PlanStore) throws -> PlanProjection {
                try PlanProjection.make(items: source.items, preferences: source.preferences, filter: filter,
                                        catalog: source.catalog)
            }
            let initial = Fixture.snapshot(Fixture.original, planned: monday)
            try store.mergeSnapshot(initial, links: [], at: monday)
            let first = try #require(store.items.first)
            var edited = first
            edited.note = Fixture.note
            edited.planned = adjusted
            try store.save(edited, replacing: first, reason: Fixture.revised)
            try store.saveWeek(start: monday, notes: .init(summary: Fixture.final), version: store.generation)
            let prior = try #require(try calendar(store).rows.first)
            let history = try #require(store.weeks.first)
            #expect(history.entries.map(\.title) == [Fixture.original])

            // A rejected read must not act like an authoritative empty result.
            let invalid = OmniSnapshot(items: [], catalog: initial.catalog)
            let revision = store.generation
            #expect(throws: Problem.self) { try store.mergeSnapshot(invalid, links: [], at: adjusted) }
            #expect(store.generation == revision)
            #expect(try calendar(store).rows == [prior])
            try store.mergeSnapshot(Fixture.snapshot(nil), links: [], at: adjusted, source: .automatic)
            #expect(try calendar(store).rows.isEmpty)
            #expect(throws: Problem.self) { try store.checkRevision(revision) }
            let reopened = PlanStore(home: home)
            let empty = try calendar(reopened)
            #expect(empty.count == .zero && !empty.stats.hasReportRows && empty.buckets.isEmpty)
            #expect(try OmniSyncChanges.missing(in: reopened.items).map(\.itemID) == [prior.id])
            #expect(reopened.weeks == [history])

            let replacement = Fixture.snapshot(Fixture.original, remoteID: Fixture.replacementID, planned: monday)
            try reopened.mergeSnapshot(replacement, links: [], at: adjusted)
            let visible = try calendar(reopened).rows
            #expect(visible.map(\.remoteID) == [Fixture.replacementID])
            #expect(visible.first?.note.isEmpty == true && visible.first?.id != prior.id)
            try reopened.mergeSnapshot(initial, links: [], at: adjusted)
            #expect(try calendar(reopened).rows == [prior])
            #expect(reopened.weeks == [history])
            #expect(try OmniSyncChanges.missing(in: reopened.items).map(\.id) == [Fixture.replacementID])
        }
    }

    @Test func invalidInputAndFailedCommitCannotPublishAndExternalReloadDiscardsOldBatch() async throws {
        try await isolated { store, home in
            let activity = store.syncActivity
            try store.mergeSnapshot(Fixture.snapshot(Fixture.original), links: [], at: Fixture.at)
            try store.mergeSnapshot(Fixture.snapshot(Fixture.revised), links: [], at: Fixture.at)
            await activity.waitForComparison()
            let last = try #require(activity.state.latest?.id)
            #expect(throws: Problem.self) {
                try store.mergeSnapshot(Fixture.snapshot(""), links: [], at: Fixture.at)
            }
            let other = PlanStore(home: home)
            try other.mergeSnapshot(Fixture.snapshot(Fixture.final), links: [], at: Fixture.at)
            #expect(throws: Problem.self) {
                try store.mergeSnapshot(Fixture.snapshot(nil), links: [], at: Fixture.at)
            }
            await activity.waitForComparison()
            #expect(activity.state.latest?.id == last && activity.state.lastChanges?.id == last)
            #expect(store.items.first?.title == Fixture.revised)
            store.reload()
            #expect(activity.state.latest == nil && activity.state.lastChanges == nil)
            #expect(store.items.first?.title == Fixture.final)
        }
    }

    @Test func clearingBeforeComparisonFinishesCannotRepublishDeletedDetails() async throws {
        try await isolated { store, _ in
            let activity = store.syncActivity
            try store.mergeSnapshot(Fixture.snapshot(Fixture.original), links: [], at: Fixture.at)
            try store.mergeSnapshot(Fixture.snapshot(Fixture.revised), links: [], at: Fixture.at)
            #expect(activity.state.comparing)
            try store.clearRemote()
            #expect(activity.state.latest == nil && activity.state.lastChanges == nil)
            #expect(!activity.state.comparing && store.lastSync == nil)
            try store.mergeSnapshot(Fixture.snapshot(Fixture.final), links: [], at: Fixture.at)
            await activity.waitForComparison()
            #expect(activity.state.latest?.changes.firstRead == true && activity.state.lastChanges == nil)
            try store.mergeSnapshot(Fixture.snapshot(nil), links: [], at: Fixture.at)
            await activity.waitForComparison()
            #expect(activity.state.lastChanges != nil)
            try store.clearRemote()
            #expect(activity.state.latest == nil && activity.state.lastChanges == nil)
            #expect(try OmniSyncChanges.missing(in: store.items).isEmpty)
        }
    }
}
