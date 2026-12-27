import Foundation
import SwiftUI
import IsleCore
import IsleStorage
import Testing
@testable import PaperIsle

@MainActor
@Suite("项目模板批次与逐份关联", .serialized)
struct ProjectTemplateBatchTests {
    private func directory() throws -> SOPProjects {
        let projects = [OmniCatalog.Project(id: "a", name: "甲", folderID: nil, status: .active),
                        OmniCatalog.Project(id: "b", name: "乙", folderID: nil, status: .active),
                        OmniCatalog.Project(id: "c", name: "甲", folderID: nil, status: .active),
                        OmniCatalog.Project(id: "d", name: "丁", folderID: "other", status: .active)]
        let catalog = OmniCatalog(folders: [.init(id: "other", name: "其他", parentID: nil)],
                                  projects: projects, taskIDs: [], parents: [:], tags: [], plannedDates: [:], displayOnly: [])
        return try SOPProjects(items: [], catalog: catalog, work: .init(), customer: nil)
    }

    @Test func batchesRejectDuplicateNamesOutOfScopeAndCrossCustomerTargets() throws {
        let scope = try directory()
        func make(_ ids: [String]) throws -> ProjectTemplateBatch {
            try ProjectTemplateBatch(directory: scope, ids: ids, pattern: ProjectTemplate.example,
                                     customer: "测试客户", start: ActionFixture.now, calendar: .current)
        }
        let preview = try make(["a", "b"])
        #expect(preview.entries.map(\.id) == ["a", "b"])
        let documents = preview.entries.flatMap { $0.template.documents }
        #expect(Set(documents.map(\.id)).count == documents.count)
        for invalid in [[], ["a", "a"], ["a", "c"], ["a", "d"], ["a", "missing"]] {
            #expect(throws: (any Error).self) { try make(invalid) }
        }
    }

    @Test func separateSavesAndReverseOrderLinksRemainIndependent() async throws {
        try await SOPFixture.run { model, entry in
            let view = ProjectTemplateWorkspace(model, customer: nil)
            let destination = try #require(model.writable.first?.mount)
            let preview = try #require(view.generate(ids: [SOPFixture.project], pattern: ProjectTemplate.example,
                                                     name: "示例客户", start: ActionFixture.now))
            await preview.value
            let documents = try #require(view.page?.template.documents)
            try #require(documents.count >= 2)
            let docs = documents.prefix(2)
            let wrong = Mount(id: destination.id, path: destination.path, mode: .readOnly)
            let rejected = try #require(view.commit(documents[0].id, linking: false, destination: wrong))
            await rejected.value
            #expect(view.issue != nil && view.notes.isEmpty)
            for output in docs {
                view.selected = output.id
                let job = try #require(view.commit(output.id, linking: false, destination: destination))
                #expect(view.commit(output.id, linking: false, destination: destination) == nil)
                await job.value
                try #require(view.notes[output.id]?.saved?.id == output.id)
            }
            #expect(model.plans.projectDocuments.isEmpty)
            for output in docs.reversed() {
                view.selected = output.id
                let job = try #require(view.commit(output.id, linking: true, destination: destination))
                await job.value
                #expect(view.notes[output.id]?.linked == true)
                #expect(model.plans.projectDocuments[SOPFixture.project]?.contains(
                    EntryKey(library: entry.library.id, document: output.id)) == true)
            }
            #expect(model.plans.items.isEmpty)
        }
    }

    @Test func saveAndLinkRequireTheRevisionsShownInTheConfirmation() async throws {
        try await SOPFixture.run { model, entry in
            let view = ProjectTemplateWorkspace(model, customer: nil)
            let shelf = try #require(model.writable.first)
            let generated = try #require(view.generate(ids: [SOPFixture.project], pattern: ProjectTemplate.example,
                                                       name: "示例客户", start: ActionFixture.now))
            await generated.value
            let output = try #require(view.output)
            let original = ProjectTemplateWorkspace.Confirmation(version: model.plans.generation,
                                                                  revision: shelf.library.revision)
            try await model.organize(.renameLibrary("改名后的知识库"), in: shelf.library)
            let current = try #require(model.writable.first)
            try #require(current.mount == shelf.mount && current.library.revision != original.revision)
            let rejected = try #require(view.commit(output.id, linking: false, destination: current.mount,
                                                     confirming: original))
            await rejected.value
            #expect(view.issue != nil && view.notes.isEmpty && view.taskDestination == nil)
            let disk = try LibraryStore.load(at: shelf.library.root)
            #expect(!disk.documents.contains { $0.id == output.id })

            let save = try #require(view.commit(output.id, linking: false, destination: current.mount))
            await save.value
            try #require(view.taskDestination == current.mount)
            let saved = try #require(model.writable.first)
            let prompt = ProjectTemplateWorkspace.Confirmation(version: model.plans.generation,
                                                               revision: saved.library.revision)
            try model.plans.mergeSnapshot(.init(items: [], catalog: ActionFixture.catalog([])), links: [])
            try #require(prompt.version != model.plans.generation)
            let link = try #require(view.commit(output.id, linking: true, destination: saved.mount, confirming: prompt))
            await link.value
            #expect(view.issue != nil && view.pendingNotes && model.plans.projectDocuments.isEmpty)
            #expect(try LibraryStore.load(at: entry.library.root).revision == saved.library.revision)
        }
    }
}
