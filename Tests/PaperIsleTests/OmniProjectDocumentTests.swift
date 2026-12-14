import Foundation
import IsleCore
import Testing
@testable import PaperIsle

struct OmniProjectDocumentTests {
    private enum Sample {
        static let project = "phase1", other = "phase2", name = "交付"
        static let taskID = "review"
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
                      links: [String: [EntryKey]] = [:], items: [PlanItem] = [],
                      sources: CustomerSources = .omni) throws -> [OmniProjectDocumentPage.Row] {
        let projects = [Sample.project, Sample.other].map { OmniCatalog.Project(id: $0, name: Sample.name, folderID: nil) }
        let tasks = items.filter { !$0.missing }.compactMap(\.remoteID)
        let catalog = OmniCatalog(folders: [], projects: projects, taskIDs: tasks, parents: [:])
        let loaded = shelves
        let indexes = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, LibraryIndex($0.library)) })
        return try OmniProjectDocumentPage(projectIDs: selected, editable: editable, catalog: catalog, documents: links,
                                           items: items, shelves: loaded, indexes: indexes, query: query, sources: sources).rows
    }

    @Test("全部来源按当前项目 ID 归并手动关联、任务和 Markdown 原文，切回默认不会保留本机文档")
    func folderSourceSwitch() throws {
        let selected = [Sample.project]
        let stalePath = PlanFacet(id: Sample.project, path: [Sample.folder, Sample.name])
        let other = PlanFacet(id: Sample.other, path: stalePath.path)
        let local = PlanItem(title: Sample.task, key: key, project: stalePath)
        let markdown = PlanItem(title: Sample.title, origin: .markdown, key: another, project: stalePath,
                                markdown: .init(line: 1, text: Sample.title, heading: nil))
        let sibling = PlanItem(title: Sample.task, key: another, project: other)
        let items = [task(Sample.taskID, Sample.project), local, markdown, sibling, PlanItem(title: Sample.name, key: key)]
        let links = [Sample.project: [key]]
        let all = try page(selected, links: links, items: items, sources: .all)
        #expect(all.map(\.id) == [key, another])
        let first = try #require(all.first?.source)
        #expect(first.projects == 1 && first.tasks == 2 && first.origins == [.omniFocus, .local])
        #expect(all.last?.source.tasks == 1 && all.last?.source.origins == [.markdown])
        let only = try page(selected, links: links, items: items)
        #expect(only.map(\.id) == [key] && only.first?.source.tasks == 1)
        #expect(try page(selected, query: Sample.secondLibrary, items: items).isEmpty)
        #expect(try page(selected, query: Sample.secondLibrary, items: items, sources: .all).map(\.id) == [another])
        #expect(try page([], items: items, sources: .all).isEmpty)
        #expect(throws: Problem.self) {
            try page(selected, editable: Sample.project, query: Sample.title, items: items, sources: .all)
        }
        #expect(throws: Problem.self) { try page(selected, items: [local, local], sources: .all) }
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

    @Test("客户项目保留手动关联，刷新后移出目录则拒绝原范围")
    func scopedManualLinks() throws {
        let folder = OmniCatalog.Folder(id: Sample.other, name: Sample.folder, parentID: nil)
        let item = PlanItem(title: Sample.title, key: key, project: PlanFacet(id: Sample.project, path: [Sample.name]))
        func results(_ folderID: String?) throws -> [OmniProjectDocumentPage.Row] {
            let project = OmniCatalog.Project(id: Sample.project, name: Sample.name, folderID: folderID)
            let catalog = OmniCatalog(folders: [folder], projects: [project], taskIDs: [], parents: [:])
            return try OmniProjectDocumentPage(projectIDs: [project.id], editable: project.id, catalog: catalog,
                documents: [project.id: [key]], items: [item], shelves: shelves, indexes: [:], query: Sample.title,
                sources: .all, projectFolderID: folder.id).rows
        }
        let rows = try results(folder.id)
        #expect(rows.map(\.id) == [key, another])
        #expect(rows.first?.source.projects == 1 && rows.first?.source.tasks == 1)
        #expect(rows.last?.source.projects == 0 && rows.last?.source.tasks == 0)
        #expect(throws: Problem.self) { try results(nil) }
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
