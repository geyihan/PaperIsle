import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct OmniProjectDocumentTests {
    private enum Sample {
        static let project = "phase1", other = "phase2", name = "交付"
        static let folder = "验收", library = "交付记录", secondLibrary = "操作手册"
        static let title = "切换流程", tag = "staging", task = "检验结果"
        static let root = URL.temporaryDirectory
    }

    private let document = Document(title: Sample.title, body: "", folderID: UUID(), tags: [Sample.tag])
    private let library = UUID(), second = UUID()
    private var key: EntryKey { EntryKey(library: library, document: document.id) }
    private var another: EntryKey { EntryKey(library: second, document: document.id) }
    private var shelves: [Shelf] {
        let folders = document.folderID.map { [LibraryFolder(id: $0, name: Sample.folder)] } ?? []
        return [(library, Sample.library), (second, Sample.secondLibrary)].map {
            Shelf(library: Library(id: $0.0, name: $0.1, revision: UUID(), root: Sample.root,
                                   documents: [document], folders: folders), mode: .local)
        }
    }

    private func task(_ remote: String, _ project: String, missing: Bool = false) -> PlanItem {
        PlanItem(title: Sample.task, origin: .omniFocus, key: key, project: PlanFacet(id: project, path: [Sample.name]),
                 remoteID: remote, missing: missing)
    }

    private func page(_ selected: [String], editable: String? = nil, query: String = "",
                      links: [String: [EntryKey]] = [:], items: [PlanItem] = []) throws -> [OmniProjectDocumentPage.Row] {
        let projects = [Sample.project, Sample.other].map { OmniCatalog.Project(id: $0, name: Sample.name, folderID: nil) }
        let tasks = items.filter { !$0.missing }.compactMap(\.remoteID)
        let catalog = OmniCatalog(folders: [], projects: projects, taskIDs: tasks, parents: [:])
        let loaded = shelves
        let indexes = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, LibraryIndex($0.library)) })
        return try OmniProjectDocumentPage(projectIDs: selected, editable: editable, catalog: catalog, documents: links,
                                           items: items, shelves: loaded, indexes: indexes, query: query).rows
    }

    @Test func folderAggregatesManualAndTaskSourcesWithoutCrossingLibraryIDs() throws {
        let links = [Sample.project: [key], Sample.other: [another, key]]
        let tasks = [task("t1", Sample.project), task("t2", Sample.other), task("gone", Sample.project, missing: true)]
        let results = try page([Sample.project, Sample.other], links: links, items: tasks)
        #expect(results.map(\.id) == [key, another])
        let first = try #require(results.first)
        #expect(first.source.projects == 2 && first.source.tasks == 2)
        #expect(first.location.contains(Sample.folder) && first.location.contains(Sample.library))
        let single = try page([Sample.project], editable: Sample.project, items: tasks)
        #expect(single.map(\.id) == [key])
        #expect(single.first?.source.projects == 0 && single.first?.source.tasks == 1)
    }

    @Test func onlySingleProjectSearchCanOfferAnUnlinkedDocument() throws {
        let selected = [Sample.project]
        #expect(try page(selected, editable: Sample.project).isEmpty)
        #expect(try page(selected, query: Sample.title).isEmpty)
        for term in [Sample.title, Sample.tag.uppercased()] {
            let found = try page(selected, editable: Sample.project, query: term)
            #expect(found.map(\.id) == [key, another])
        }
        let filtered = try page(selected, editable: Sample.project, query: Sample.secondLibrary)
        #expect(filtered.map(\.id) == [another])
        #expect(throws: Problem.self) { try page(selected, editable: Sample.other, query: Sample.title) }
        #expect(throws: Problem.self) { try page([Sample.project, Sample.other], editable: Sample.other) }
        #expect(throws: Problem.self) { try page(selected, editable: Sample.project, query: "\n") }
        let tooLong = String(repeating: Sample.name, count: PlannerLayout.filterLimit)
        #expect(throws: Problem.self) { try page(selected, editable: Sample.project, query: tooLong) }
    }

    @Test func unavailableDocumentStaysVisibleWithoutRebindingToSameNamedCopy() throws {
        let detached = EntryKey(library: UUID(), document: document.id)
        let links = [Sample.project: [detached]]
        let results = try page([Sample.project], editable: Sample.project, links: links)
        let missing = try #require(results.first)
        #expect(results.count == 1 && missing.id == detached && !missing.available)
        #expect(missing.source.projects == 1 && missing.source.tasks == 0)
        #expect(try page([Sample.other], links: links).isEmpty)
    }
}
