import Foundation
import SwiftUI
import Testing
import IsleCore
import IsleStorage
@testable import PaperIsle

@Suite("项目档案与交付稿隔离")
@MainActor
struct DossierIntegrationTests {
    private struct SavedHistory: Decodable {
        let revision: UUID
        let rows: [DossierHistorySnapshot]
    }

    private enum Sample {
        static let damaged = Data("unrecognized archive".utf8)
        static let localTitle = "保留本机计划"
        static let waiting = "synthetic_waiting", source = "synthetic_source"
        static let snapshot = OmniSnapshot(items: [], catalog: ActionFixture.catalog([]))
    }

    private func recordHistory(in home: URL) throws -> Data {
        let now = ActionFixture.now, catalog = Sample.snapshot.catalog
        let context = ReportContext(kind: .project, date: PlanPolicy.calendar.startOfDay(for: now),
                                    filter: .init(project: .project(ActionFixture.facet.id)))
        let delivery = try ProjectDelivery(context: context, catalog: catalog, items: [], now: now)
        let history = try ProjectDossierHistory(home: home, context: context, delivery: delivery,
                                                catalog: catalog, work: .init(), opened: now, synced: now)
        try history.confirm(checking: {})
        return try Data(contentsOf: home.appending(path: DossierHistoryPolicy.file))
    }

    @Test func sameNamedEmptyProjectsCannotSwapTheirDeliveryPages() async throws {
        try await SOPFixture.run { model, _ in
            let ids = try #require(model.plans.catalog?.projects.map(\.id))
            let first = try #require(ids.first), other = try #require(ids.last)
            #expect(first != other)
            let day = PlanPolicy.calendar.startOfDay(for: .now)
            let inputs = try [first, other].map { id in
                try DeliveryInput(store: model.plans, shelves: model.shelves,
                    context: ReportContext(kind: .project, date: day, filter: .init(project: .project(id))))
            }
            let pages = try inputs.map { try $0.load() }
            #expect(pages[0].name == pages[1].name && pages[0] != pages[1])
            await #expect(throws: (any Error).self) {
                try await ProjectDossierSession.load(model, input: inputs[0], delivery: pages[1])
            }
        }
    }

    @Test func clearReportsPartialFailureAndLeavesUnrecognizedHistoryIntact() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.mergeSnapshot(Sample.snapshot, links: [])
        let file = home.appendingPathComponent(DossierHistoryPolicy.file)
        let ledger = home.appending(path: FollowUpLedger.Policy.file)
        for target in [file, ledger] { try Sample.damaged.write(to: target, options: .atomic) }
        let complete = try store.clearRemote()
        #expect(!complete && store.catalog == nil && store.lastSync == nil)
        let retry = try #require(store.remoteCleanup)
        #expect(retry.historyOnly)
        #expect(try store.clearRemote(retry) == false)
        for target in [file, ledger] { #expect(try Data(contentsOf: target) == Sample.damaged) }
    }

    @Test func retryHistoryAfterRestartKeepsLocalPlanBytesAndDoesNotRequireSync() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        let local = PlanItem(title: Sample.localTitle)
        try store.save(local, replacing: nil)
        try store.mergeSnapshot(Sample.snapshot, links: [], at: ActionFixture.now)
        let history = home.appending(path: DossierHistoryPolicy.file)
        let saved = try recordHistory(in: home)
        try Sample.damaged.write(to: history, options: .atomic)
        let full = try #require(store.remoteCleanup)
        #expect(!full.historyOnly)
        #expect(try store.clearRemote(full) == false)
        let plan = home.appending(path: PlanArchivePolicy.file)
        let retained = try Data(contentsOf: plan)
        try saved.write(to: history, options: .atomic)
        let reopened = PlanStore(home: home)
        let retry = try #require(reopened.remoteCleanup)
        #expect(retry.historyOnly && reopened.lastSync == nil)
        #expect(throws: Problem.self) { try reopened.clearRemote(full) }
        #expect(try Data(contentsOf: history) == saved)
        #expect(try reopened.clearRemote(retry))
        let empty = try Data(contentsOf: history)
        #expect(try JSONDecoder().decode(SavedHistory.self, from: empty).rows.isEmpty)
        #expect(try reopened.clearRemote(retry))
        #expect(try Data(contentsOf: history) == empty)
        #expect(reopened.generation == retry.version && reopened.items == [local])
        #expect(try Data(contentsOf: plan) == retained)
    }

    @Test func historyRetryCannotClearANewerSyncOrReplaceAnyOfItsHistory() throws {
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home)
        try store.mergeSnapshot(Sample.snapshot, links: [])
        #expect(try store.clearRemote())
        let retry = try #require(store.remoteCleanup)
        let check = store.reviewRevisionCheck()
        let other = PlanStore(home: home)
        try other.mergeSnapshot(Sample.snapshot, links: [], at: ActionFixture.now)
        let history = try recordHistory(in: home)
        let journal = AwaitJournal(home: home)
        let origin = AwaitJournal.Origin(source: Sample.source, started: ActionFixture.now)
        let state = AwaitJournal.State(origins: [Sample.waiting: origin])
        try JSONEncoder().encode(state).write(to: home.appending(path: AwaitJournal.Policy.file), options: .atomic)
        let key = try FollowUpKey(FollowUpTests.waiting(Sample.waiting), rules: FollowUpTests.rules)
        try FollowUpLedger(home: home).write(.contacted, for: key, at: ActionFixture.now, home: home) {}
        #expect(throws: Problem.self) { try store.clearRemote(retry) }
        #expect(throws: Problem.self) { try journal.clearHistory(checking: check) }
        #expect(throws: Problem.self) { try FollowUpLedger.clear(home: home, checking: check) }
        #expect(throws: Problem.self) { try ProjectDossierHistory.clear(home: home, checking: check) }
        store.reload()
        #expect(throws: Problem.self) { try store.clearRemote(retry) }
        #expect(store.lastSync == ActionFixture.now)
        #expect(try journal.read() == state)
        #expect(try FollowUpLedger(home: home).log(key) != nil)
        #expect(try Data(contentsOf: home.appending(path: DossierHistoryPolicy.file)) == history)
    }

    @Test func confirmedSnapshotPreservesExternalReportAndExpiresWhenDocumentUnlinked() async throws {
        try await SOPFixture.run { model, entry in
            let store = model.plans, project = SOPFixture.project
            try store.setProjectDocument(entry.id, projectID: project, linked: true, version: store.generation)
            let context = ReportContext(kind: .project, date: PlanPolicy.calendar.startOfDay(for: .now),
                                        filter: .init(project: .project(project)))
            let input = try DeliveryInput(store: store, shelves: model.shelves, context: context)
            let delivery = try input.load()
            var draft = DeliveryDraft()
            draft.audience = .external
            draft.external.summary = "公开说明"
            draft.team.summary = "内部核对信息"
            draft.external.materials.insert(entry.id)
            let original = try delivery.report(draft, asOf: input.opened)
            let session = try await ProjectDossierSession.load(model, input: input, delivery: delivery)
            try session.check(model)
            let saved = try await session.saveSnapshot(model)
            try saved.check(model)
            #expect(saved.current(model))
            #expect(store.generation == input.version && store.items.isEmpty)
            let report = try input.load().report(draft, asOf: input.opened)
            #expect(report.body.utf8.elementsEqual(original.body.utf8))
            #expect(!report.body.contains(draft.team.summary) && !report.body.contains(entry.id.link))
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
            for scheme in [ColorScheme.light, .dark] {
                let host = NSHostingView(rootView: DossierButton(model: model, input: input, page: delivery)
                    .environment(\.colorScheme, scheme).frame(width: DeliveryUI.metricsWidth))
                #expect(host.fittingSize.height > .zero)
                let panels = VStack {
                    DossierTimelinePanel(timeline: saved.dossier.timeline)
                    DossierDecisionsPanel(decisions: saved.dossier.decisions) { _ in Issue.record("未选择原文") }
                    DossierHistoryPanel(history: saved.dossier.history) { Issue.record("未确认快照") }
                }
                let review = NSHostingView(rootView: panels.environment(\.colorScheme, scheme)
                    .frame(width: MeetingUI.minimumWidth))
                #expect(review.fittingSize.height.isFinite && review.fittingSize.height > .zero)
            }
            try store.setProjectDocument(entry.id, projectID: project, linked: false, version: store.generation)
            #expect(!saved.current(model))
            #expect(throws: Problem.self) { try saved.check(model) }
            await #expect(throws: (any Error).self) { try await saved.saveSnapshot(model) }
            await #expect(throws: (any Error).self) {
                try await ProjectDossierSession.load(model, input: input, delivery: delivery)
            }
            let history = model.files.home.appendingPathComponent(DossierHistoryPolicy.file)
            let before = try JSONDecoder().decode(SavedHistory.self, from: Data(contentsOf: history))
            #expect(before.rows.count == 1)
            #expect(try store.clearRemote())
            let after = try JSONDecoder().decode(SavedHistory.self, from: Data(contentsOf: history))
            #expect(after.rows.isEmpty && before.revision != after.revision)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }
}
