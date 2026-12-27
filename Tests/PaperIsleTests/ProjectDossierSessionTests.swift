import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("项目档案的交付来源与授权", .serialized)
struct ProjectDossierSessionTests {
    private typealias Session = ProjectDossierSession

    private enum Sample {
        static let project = ActionFixture.facet
        static let record = OmniPlanRecord(id: "review", title: "复核样稿", project: project, tags: [],
                                           planned: nil, due: nil, completed: nil, status: .open)
        static let catalog = ActionFixture.catalog([ActionFixture.item(record.id)])
        static let changedTitle = "复核修订稿"
        static let shared = "只读测试库"
        static let monitorTimeout = Duration.seconds(5)
    }

    private func expectInvalidation(_ watch: Task<Void, Error>) async {
        let deadline = Task {
            try await Task.sleep(for: Sample.monitorTimeout)
            watch.cancel()
        }
        defer { deadline.cancel(); watch.cancel() }
        await #expect(throws: Problem.self) { try await watch.value }
    }

    private func isolated(_ body: (Workspace, Entry, DeliveryInput, ProjectDelivery) async throws -> Void) async throws {
        try await SOPFixture.run { model, entry in
            let store = model.plans
            try store.mergeSnapshot(.init(items: [Sample.record], catalog: Sample.catalog), links: [])
            try store.setProjectDocument(entry.id, projectID: Sample.project.id, linked: true, version: store.generation)
            let context = ReportContext(kind: .project, date: PlanPolicy.calendar.startOfDay(for: .now),
                                        filter: .init(project: .project(Sample.project.id)))
            let input = try DeliveryInput(store: store, shelves: model.shelves, context: context)
            try await body(model, entry, input, input.load())
        }
    }

    @Test func validDeliveryIsReadOnly() async throws {
        try await isolated { model, entry, input, delivery in
            let file = model.files.home.appending(path: PlanArchivePolicy.file)
            let bytes = try Data(contentsOf: file)
            let page = try await Session.load(model, input: input, delivery: delivery)
            try page.check(model)
            #expect(page.current(model))
            #expect(page.dossier.delivery == delivery && page.dossier.history.snapshots.isEmpty)
            #expect(page.dossier.delivery.records.map(\.title) == [Sample.record.title])
            #expect(Set(page.dossier.decisions.documents.keys) == [entry.id])
            let preview = try await page.preview(entry.id, in: model)
            #expect(preview.id == entry.id && preview.doc == entry.doc)
            #expect(model.plans.generation == input.version && model.taskLinks.items.isEmpty)
            #expect(model.omniRefresh.reading == nil && !model.omniWrites.busy)
            #expect(try Data(contentsOf: file) == bytes)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }

    @Test func unlinkedMaterialCannotBeRestoredByAnOldDeliveryOrDirectPreview() async throws {
        try await isolated { model, entry, input, delivery in
            let store = model.plans
            try store.setProjectDocument(entry.id, projectID: Sample.project.id, linked: false, version: input.version)
            let latest = try DeliveryInput(store: store, shelves: model.shelves, context: input.context)
            let updated = try latest.load()
            try #require(updated.records == delivery.records && updated.materials.isEmpty)
            await #expect(throws: Problem.self) { try await Session.load(model, input: latest, delivery: delivery) }
            let page = try await Session.load(model, input: latest, delivery: updated)
            try page.check(model)
            #expect(model.materialEntry(entry.id)?.doc == entry.doc && page.dossier.decisions.documents.isEmpty)
            await #expect(throws: Problem.self) { try await page.preview(entry.id, in: model) }
        }
    }

    @Test func excludingTheProjectInvalidatesTheOpenPageAndFrozenInput() async throws {
        try await isolated { model, _, input, delivery in
            let page = try await Session.load(model, input: input, delivery: delivery)
            let store = model.plans
            let original = store.preferences
            var preferences = original
            preferences.workScope = .init(excludedProjects: [Sample.project.id])
            try store.configure(preferences)
            #expect(store.generation != input.version)
            #expect(!page.current(model))
            #expect(throws: Problem.self) { try page.check(model) }
            await #expect(throws: Problem.self) { try await Session.load(model, input: input, delivery: delivery) }
            let excluded = try DeliveryInput(store: store, shelves: model.shelves, context: input.context)
            await #expect(throws: Problem.self) { try await Session.load(model, input: excluded, delivery: delivery) }

            try store.configure(original)
            let restored = try DeliveryInput(store: store, shelves: model.shelves, context: input.context)
            try #require(restored.version != input.version)
            let updated = try restored.load()
            try #require(updated == delivery)
            #expect(!page.current(model))
            await #expect(throws: Problem.self) { try await Session.load(model, input: input, delivery: delivery) }
            let reopened = try await Session.load(model, input: restored, delivery: updated)
            try reopened.check(model)
        }
    }

    @Test func externalRevocationBlocksVerificationAndReload() async throws {
        try await isolated { model, entry, input, delivery in
            let page = try await Session.load(model, input: input, delivery: delivery)
            let report = DeliveryAccess(model)
            try report.check(model, input: input)
            let original = try LocalState.read(from: model.files.settings)
            var settings = original
            settings.extensions?.set(.appleIntelligence, enabled: true)
            try settings.save(to: model.files.settings)
            try report.check(model, input: input, history: input.source)
            settings.extensions?.set(.omniFocus, enabled: false)
            try settings.save(to: model.files.settings)
            #expect(throws: Problem.self) { try report.check(model, input: input) }
            #expect(throws: Problem.self) { try report.check(model, input: input, history: input.source) }
            await expectInvalidation(Task { try await report.monitor() })
            #expect(throws: Problem.self) { try page.check(model) }
            await #expect(throws: Problem.self) { try await page.preview(entry.id, in: model) }
            await #expect(throws: Problem.self) { try await Session.load(model, input: input, delivery: delivery) }
            await expectInvalidation(Task { try await page.monitor(model) })
            try original.save(to: model.files.settings)
            #expect(!page.current(model))
            #expect(throws: Problem.self) { try page.check(model) }
        }
    }

    @Test func reauthorizingDoesNotReviveTheRevokedSession() async throws {
        try await isolated { model, _, input, delivery in
            let page = try await Session.load(model, input: input, delivery: delivery)
            let original = DeliveryAccess(model)
            try model.configureExtensions { $0.set(.omniFocus, enabled: false) }
            #expect(!page.current(model))
            await #expect(throws: Problem.self) { try await Session.load(model, input: input, delivery: delivery) }
            try model.configureExtensions { $0.set(.omniFocus, enabled: true) }
            #expect(throws: Problem.self) { try original.checkAccess() }
            try DeliveryAccess(model).check(model, input: input)
            #expect(!page.current(model))
            #expect(throws: Problem.self) { try page.check(model) }
            let reopened = try await Session.load(model, input: input, delivery: delivery)
            try reopened.check(model)
        }
    }

    @Test func matchingIDsAndTotalsCannotAuthenticateEditedContent() async throws {
        try await isolated { model, entry, input, delivery in
            var altered = try #require(model.plans.items.first { $0.remoteID == Sample.record.id })
            altered.title = Sample.changedTitle
            let forged = try ProjectDelivery(context: input.context, catalog: Sample.catalog, items: [altered],
                                             documents: [entry.id], shelves: model.shelves, now: input.opened)
            try #require(forged.records.map(\.id) == delivery.records.map(\.id))
            try #require(forged.records.first?.title != delivery.records.first?.title)
            try #require(forged.totals == delivery.totals)
            await #expect(throws: Problem.self) { try await Session.load(model, input: input, delivery: forged) }
            let page = try await Session.load(model, input: input, delivery: delivery)
            try page.check(model)
        }
    }

    @Test func emptyNamesakeCannotStandInForSelectedProject() async throws {
        try await SOPFixture.run { model, _ in
            let store = model.plans
            let namesake = try #require(store.catalog?.projects.first {
                $0.id != Sample.project.id && $0.name == Sample.project.name
            })
            let date = PlanPolicy.calendar.startOfDay(for: .now)
            let selected = ReportContext(kind: .project, date: date,
                                         filter: .init(project: .project(Sample.project.id)))
            let other = ReportContext(kind: .project, date: date, filter: .init(project: .project(namesake.id)))
            let input = try DeliveryInput(store: store, shelves: model.shelves, context: selected)
            let expected = try input.load()
            let wrong = try DeliveryInput(store: store, shelves: model.shelves, context: other).load()
            try #require(expected.name == wrong.name && expected.records.isEmpty && wrong.records.isEmpty)
            try #require(expected.totals == wrong.totals && expected.projectID != wrong.projectID)
            await #expect(throws: Problem.self) { try await Session.load(model, input: input, delivery: wrong) }
            let page = try await Session.load(model, input: input, delivery: expected)
            #expect(page.dossier.projectID == Sample.project.id && page.dossier.folderPath == nil)
        }
    }

    @Test func aReplacedSourceBlocksBothPreviewAndSnapshotPublication() async throws {
        try await isolated { model, entry, input, delivery in
            let page = try await Session.load(model, input: input, delivery: delivery)
            try #require(page.dossier.history.canConfirm && page.dossier.decisions.documents[entry.id] != nil)
            var replacement = entry.doc
            replacement.body = Sample.changedTitle
            let saved = try LibraryStore.save(replacement, in: entry.library)
            // A change between the initial load and arming the file watch
            // must invalidate the edition even without a second event.
            let copy = page
            await expectInvalidation(Task { try await page.monitor(model) })
            #expect(!copy.current(model))
            #expect(throws: Problem.self) { try copy.check(model) }
            await #expect(throws: Problem.self) { try await page.preview(entry.id, in: model) }
            await #expect(throws: Problem.self) { try await page.saveSnapshot(model) }
            try page.dossier.history.checkRevision()
            #expect(try LibraryStore.load(at: entry.library.root).revision == saved.revision)
        }
    }

    @Test func cancellingTheWatchBeforeSavingDoesNotExpireTheSession() async throws {
        try await isolated { model, _, input, delivery in
            let page = try await Session.load(model, input: input, delivery: delivery)
            let monitor = Task { try await page.monitor(model) }
            await Task.yield()
            monitor.cancel()
            _ = await monitor.result
            try page.check(model)
            let confirmed = try await page.saveSnapshot(model)
            #expect(confirmed.dossier.history.snapshots == [page.dossier.history.current])
            try confirmed.check(model)
        }
    }

    @Test(arguments: [false, true])
    func grantChecksAreIndependentOfFullPlanAndLinkValidation(editLinks: Bool) async throws {
        try await isolated { model, entry, input, _ in
            let access = try ProjectDossierSessionGuard(model, input: input)
            try access.checkSources()
            if editLinks {
                let links = TaskLinkStore(home: model.files.home)
                try links.reserve(id: UUID(), key: entry.id, anchor: nil, title: Sample.changedTitle)
            } else {
                let external = PlanStore(home: model.files.home)
                try external.save(PlanItem(title: Sample.changedTitle), replacing: nil)
            }
            // File changes do not alter the mount permit. They are still
            // rejected at the batch boundary and before delivery to the UI.
            try access.checkAccess()
            #expect(throws: Problem.self) { try access.checkSources() }
            #expect(throws: Problem.self) { try access.check(model) }
        }
    }

    @Test(arguments: [false, true])
    func changingOneOfTwoLibrariesInvalidatesTheEntireObservation(revoke: Bool) async throws {
        try await isolated { model, entry, earlier, _ in
            let root = model.files.home.appending(path: Sample.shared, directoryHint: .isDirectory)
            let seed = try LibraryStore.create(at: root, name: Sample.shared, hierarchical: true)
            let other = try LibraryStore.save(entry.doc, in: seed)
            try await model.addLibrary(url: root)
            let shared = EntryKey(library: other.id, document: entry.id.document)
            let store = model.plans
            try store.setProjectDocument(shared, projectID: Sample.project.id, linked: true, version: store.generation)
            let input = try DeliveryInput(store: store, shelves: model.shelves, context: earlier.context)
            let page = try await Session.load(model, input: input, delivery: input.load())
            let access = try ProjectDossierSessionGuard(model, input: input)
            let report = DeliveryAccess(model)
            try report.check(model, input: input, history: input.source)
            try #require(Set(page.dossier.decisions.documents.keys) == [entry.id, shared])
            try BriefingEvidence.verifyMaterials(page.dossier.decisions.documents, checkAccess: access.checkAccess)
            let monitor = Task { try await page.monitor(model) }
            defer { monitor.cancel() }
            await Task.yield()
            if revoke {
                var settings = try LocalState.read(from: model.files.settings)
                settings.mounts.removeAll { $0.id == other.id }
                settings.baselines?.removeAll { $0.libraryID == other.id }
                try settings.save(to: model.files.settings)
                #expect(throws: Problem.self) { try access.checkAccess() }
                #expect(throws: Problem.self) { try report.checkAccess() }
                #expect(throws: Problem.self) { try report.check(model, input: input) }
                #expect(throws: Problem.self) { try report.check(model, input: input, history: input.source) }
            } else {
                var replacement = entry.doc
                replacement.body = Sample.changedTitle
                _ = try LibraryStore.save(replacement, in: other)
                try access.checkAccess()
            }
            await expectInvalidation(monitor)
            #expect(!page.current(model))
            #expect(throws: Problem.self) { try page.check(model) }
            await #expect(throws: Problem.self) { try await page.preview(entry.id, in: model) }
            await #expect(throws: Problem.self) { try await page.preview(shared, in: model) }
            await #expect(throws: Problem.self) { try await page.saveSnapshot(model) }
            try page.dossier.history.checkRevision()
        }
    }
}
