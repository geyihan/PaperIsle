import Foundation
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("项目模板笔记保存与独立关联", .serialized)
struct ProjectTemplateNoteTests {
    private func output() -> ProjectTemplate.Output {
        .init(id: UUID(), title: "项目交付核对", body: "# 交付\n\n- [ ] 核对文档")
    }

    private func note(_ output: ProjectTemplate.Output, in model: Workspace, library: UUID,
                      project: PlanFacet = ActionFixture.facet,
                      customer: OmniCustomerScope? = nil) throws -> ProjectTemplateNote {
        try ProjectTemplateNote(model: model, customer: customer, project: project, library: library, output: output)
    }

    @Test func separateSaveAndAssociationSurvivePlanRefreshWithoutCopyingTheNote() async throws {
        try await SOPFixture.run { model, entry in
            let generated = output(), library = entry.library.id
            let key = EntryKey(library: library, document: generated.id)
            let first = try note(generated, in: model, library: library)
            let version = model.plans.generation
            #expect(first.saved == nil && !first.linked)
            await #expect(throws: (any Error).self) { try await first.link(model) }
            try await first.save(model)
            let saved = try #require(first.saved)
            #expect(saved.id == generated.id && saved.title == generated.title && saved.body == generated.body)
            #expect(model.plans.projectDocuments.isEmpty && model.plans.generation == version)
            await #expect(throws: (any Error).self) { try await first.save(model) }
            try model.plans.mergeSnapshot(.init(items: [], catalog: ActionFixture.catalog([])), links: [])
            await #expect(throws: (any Error).self) { try await first.link(model) }
            #expect(first.saved == saved && !first.linked && model.plans.projectDocuments.isEmpty)
            let resumed = try note(generated, in: model, library: library)
            #expect(resumed.saved == saved && !resumed.linked)
            try await resumed.link(model)
            #expect(resumed.linked && model.plans.projectDocuments[SOPFixture.project] == [key])
            await #expect(throws: (any Error).self) { try await resumed.link(model) }
            let reopened = try note(generated, in: model, library: library)
            #expect(reopened.saved == saved && reopened.linked)
            let disk = try LibraryStore.load(at: entry.library.root)
            #expect(disk.documents.filter { $0.id == saved.id } == [saved])
            #expect(disk.documents.count == entry.library.documents.count + 1)
            let plan = PlanStore(home: model.files.home)
            #expect(plan.projectDocuments[SOPFixture.project] == [key])
            #expect(plan.items.isEmpty && model.taskLinks.items.isEmpty)
        }
    }

    @Test func nameOrIdentityCollisionAndInvalidOutputNeverOverwriteTheOriginal() async throws {
        try await SOPFixture.run { model, entry in
            let before = entry.library
            let generated = output()
            let conflicting: [ProjectTemplate.Output] = [
                .init(id: UUID(), title: entry.doc.title.lowercased(), body: entry.doc.body),
                .init(id: entry.doc.id, title: entry.doc.title, body: generated.body),
                .init(id: entry.doc.id, title: generated.title, body: entry.doc.body),
                .init(id: UUID(), title: "", body: generated.body),
                .init(id: UUID(), title: generated.title, body: " \n "),
                .init(id: UUID(), title: generated.title, body: "正文\u{0}"),
                .init(id: UUID(), title: generated.title, body: String(repeating: "文", count: Policy.maxNote + 1))
            ]
            for value in conflicting {
                #expect(throws: (any Error).self) { try note(value, in: model, library: before.id) }
            }
            let after = try LibraryStore.load(at: before.root)
            #expect(after.revision == before.revision)
            #expect(model.plans.projectDocuments.isEmpty)
        }
    }

    @Test func readonlyLibraryMissingCustomerOrExcludedProjectCannotReceiveANote() async throws {
        try await SOPFixture.run { model, entry in
            let generated = output(), library = entry.library.id
            let root = model.files.home.appending(path: "只读资料")
            let external = try LibraryStore.create(at: root, name: "只读库", hierarchical: true)
            try await model.addLibrary(url: root)
            #expect(throws: (any Error).self) { try note(generated, in: model, library: external.id) }
            #expect(throws: (any Error).self) {
                try note(generated, in: model, library: library, customer: .init(folderID: "missing"))
            }
            #expect(throws: (any Error).self) {
                try note(generated, in: model, library: library,
                         project: .init(id: SOPFixture.project, path: ["同标识但已改名"]))
            }
            var preferences = model.plans.preferences
            preferences.workScope = .init(excludedProjects: [SOPFixture.project])
            try model.plans.configure(preferences)
            #expect(throws: (any Error).self) { try note(generated, in: model, library: library) }
            #expect(try LibraryStore.load(at: root).documents.isEmpty)
            #expect(try LibraryStore.load(at: entry.library.root).revision == entry.library.revision)
        }
    }

    @Test(arguments: [false, true])
    func losingAccessNeverDeletesTheSavedResult(afterSave: Bool) async throws {
        try await SOPFixture.run { model, entry in
            let output = output()
            let draft = try note(output, in: model, library: entry.library.id)
            if afterSave { try await draft.save(model) }
            try LocalState(examples: false).save(to: model.files.settings)
            if afterSave {
                await #expect(throws: (any Error).self) { try await draft.link(model) }
            } else {
                await #expect(throws: (any Error).self) { try await draft.save(model) }
            }
            let disk = try LibraryStore.load(at: entry.library.root)
            #expect(disk.documents.contains { $0.id == output.id } == afterSave)
            #expect(!draft.linked && model.plans.projectDocuments.isEmpty)
        }
    }

    @Test func externalEditBetweenConfirmationStepsIsPreservedAndBlocksAssociation() async throws {
        try await SOPFixture.run { model, entry in
            let draft = try note(output(), in: model, library: entry.library.id)
            try await draft.save(model)
            var edited = try #require(draft.saved)
            edited.body += "\n- 真实操作前再次复核"
            let disk = try LibraryStore.load(at: entry.library.root)
            _ = try LibraryStore.save(edited, in: disk)
            await #expect(throws: (any Error).self) { try await draft.link(model) }
            let current = try LibraryStore.load(at: entry.library.root)
            #expect(current.documents.first { $0.id == edited.id }?.body == edited.body)
            #expect(!draft.linked && model.plans.projectDocuments.isEmpty)
        }
    }
}
