import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("客户工作台文档与原文打开校验")
struct CustomerWorkbenchDocumentsTests {
    private enum Sample {
        static let folder = "root", child = "child", empty = "empty", other = "other"
        static let project = "project", nested = "nested", outside = "outside", lost = "lost"
        static let projects = [project, nested]
        static let remote = "remote", missing = "missing"
        static let customer = "客户", name = "交付", task = "确认验收", title = "验收单"
        static let library = "资料", path = "复核", body = "仅正文出现的内容"
        static let root = URL.temporaryDirectory.appending(path: library)
        static let line = 1
    }

    private let library = UUID(), revision = UUID()
    private let document = Document(title: Sample.title, body: Sample.body)
    private let second = Document(title: Sample.title, body: Sample.body)
    private var key: EntryKey { .init(library: library, document: document.id) }
    private var another: EntryKey { .init(library: library, document: second.id) }
    private var project: PlanFacet { .init(id: Sample.project, path: [Sample.customer, Sample.name]) }
    private var remote: PlanItem {
        PlanItem(title: Sample.task, origin: .omniFocus, key: key, project: project, remoteID: Sample.remote)
    }
    private var local: PlanItem { PlanItem(title: Sample.task, key: key, project: project) }
    private var markdown: PlanItem {
        PlanItem(title: Sample.task, origin: .markdown, key: another, project: project,
                 markdown: .init(line: Sample.line, text: Sample.task, heading: nil))
    }

    private func shelf(id: UUID? = nil, version: UUID? = nil, root: URL = Sample.root,
                       docs: [Document]? = nil, mode: AccessMode = .local) -> Shelf {
        Shelf(library: Library(id: id ?? library, name: Sample.library, revision: version ?? revision,
                               root: root, documents: docs ?? [document, second]), mode: mode)
    }

    private func page(_ selected: [String] = Sample.projects, folder: String = Sample.folder,
                      sources: CustomerSources = .omni, work: PlanWorkScope = .init(),
                      links: [String: [EntryKey]] = [:], items: [PlanItem] = [],
                      shelves: [Shelf]? = nil, indexes: [UUID: LibraryIndex] = [:]) throws -> CustomerWorkbenchDocuments {
        let catalog = OmniCatalog(folders: [
            .init(id: Sample.folder, name: Sample.customer, parentID: nil),
            .init(id: Sample.child, name: Sample.name, parentID: Sample.folder),
            .init(id: Sample.other, name: Sample.customer, parentID: nil),
            .init(id: Sample.empty, name: Sample.customer, parentID: nil)
        ], projects: [
            .init(id: Sample.project, name: Sample.name, folderID: Sample.folder),
            .init(id: Sample.nested, name: Sample.name, folderID: Sample.child),
            .init(id: Sample.outside, name: Sample.name, folderID: Sample.other)
        ], taskIDs: items.filter { !$0.missing }.compactMap(\.remoteID), parents: [:])
        return try CustomerWorkbenchDocuments(projectIDs: selected, folderID: folder, sources: sources,
                                           catalog: catalog, workScope: work, documents: links,
                                           items: items, shelves: shelves ?? [shelf()], indexes: indexes)
    }

    @Test("仅匹配客户实际项目、文档属性与当前来源备注，不按同名项目扩展")
    func scopedMatches() throws {
        let c = OmniCatalog.Folder(id: Sample.folder, name: Sample.customer, parentID: nil)
        let p = OmniCatalog.Project(id: Sample.project, name: Sample.name, folderID: c.id)
        let q = OmniCatalog.Project(id: Sample.outside, name: Sample.name, folderID: nil)
        let catalog = OmniCatalog(folders: [c], projects: [p, q], taskIDs: [], parents: [:])
        var inside = local, outside = local
        inside.note = "提交三份附件"
        outside.id = UUID()
        outside.project = .init(id: q.id, path: [q.name])
        outside.key = another
        outside.note = inside.note
        var one = document, two = second
        one.attributes = ["版本说明": "初稿"]
        two.attributes = one.attributes
        func matches(_ term: String, sources: CustomerSources = .all) throws -> OmniProjectDocumentPage {
            try .init(projectIDs: [p.id], editable: nil, catalog: catalog, documents: [:], items: [inside, outside],
                      shelves: [shelf(docs: [one, two])], indexes: [:], query: term, sources: sources, customer: c.id)
        }
        #expect(try matches("初稿").rows.map(\.id) == [key])
        #expect(try matches("版本说明").rows.map(\.id) == [key])
        #expect(try matches("三份").results.map(\.id) == [.task(inside.id)])
        #expect(try matches("三份", sources: .omni).results.isEmpty)
        #expect(try matches(p.name).results.filter { $0.id == .project(q.id) }.isEmpty)
        #expect(try matches(Sample.task).results.contains { $0.id == .task(inside.id) })
        #expect(throws: Problem.self) { try matches(String(repeating: "文", count: Policy.maxQuery + 1)) }
    }

    @Test("按双 UUID 聚合，空项目保留手动关联，失联任务和同名项目不贡献文档")
    func membershipAndOrigins() throws {
        let absent = EntryKey(library: UUID(), document: document.id)
        let ignored = EntryKey(library: library, document: UUID())
        let links = [Sample.project: [absent, key], Sample.nested: [key], Sample.outside: [another],
                     Sample.lost: [ignored]]
        let missing = PlanItem(title: Sample.task, origin: .omniFocus, key: ignored, project: project,
                               remoteID: Sample.missing, missing: true)
        let outside = PlanItem(title: Sample.task, key: ignored, project: .init(id: Sample.outside, path: project.path))
        let items = [remote, local, markdown, outside, missing, PlanItem(title: Sample.task, key: ignored)]
        let filtered = try page(links: links, items: items)
        #expect(filtered.rows.map(\.id) == [key, absent])
        #expect(filtered.available == 1 && filtered.rows.last?.available == false)
        #expect(filtered.rows.first?.source.projects == 2 && filtered.rows.first?.source.tasks == 1)
        let all = try page([Sample.nested, Sample.project], sources: .all, links: links, items: items)
        #expect(all.rows.map(\.id) == [key, another, absent])
        #expect(all.available == 2 && all.rows.first?.source.tasks == 2)
        #expect(all.rows.first?.source.origins == [.local, .omniFocus])
        #expect(all.rows.first(where: { $0.id == another })?.source.origins == [.markdown])
        let child = try page([Sample.nested], folder: Sample.child, links: links, items: items)
        #expect(child.rows.map(\.id) == [key] && child.rows.first?.source.tasks == 0)
    }

    @Test("完整性校验区分空文件夹、过期目录、重复项目和范围排除")
    func currentScope() throws {
        let links = [Sample.project: [key], Sample.nested: [another]]
        #expect(try page([], folder: Sample.empty, links: links).rows.isEmpty)
        #expect(throws: Problem.self) { try page([], folder: Sample.lost) }
        #expect(throws: Problem.self) { try page([], folder: "") }
        for invalid in [[], [Sample.project], [Sample.project, Sample.project], [Sample.project, Sample.outside]] {
            #expect(throws: Problem.self) { try page(invalid, links: links) }
        }
        let excluded = PlanWorkScope(excludedFolders: [Sample.child])
        #expect(throws: Problem.self) { try page(work: excluded, links: links) }
        #expect(throws: Problem.self) { try page([], folder: Sample.child, work: excluded) }
        #expect(try page([Sample.project], work: excluded, links: links).rows.map(\.id) == [key])
        let hidden = PlanWorkScope(excludedProjects: [Sample.project])
        #expect(try page([Sample.nested], work: hidden, links: links, items: [remote]).rows.map(\.id) == [another])
    }

    @Test("已卸载和已删文档仅保留不可用行，不按标题或单个 UUID 替代")
    func exactKeys() throws {
        let other = shelf(id: UUID())
        let copy = EntryKey(library: other.id, document: document.id)
        let links = [Sample.project: [key, copy]]
        let both = try page(links: links, shelves: [shelf(), other])
        #expect(both.rows.map(\.id) == [key, copy] && both.available == 2)
        let removed = try page(links: links, shelves: [shelf(docs: [second]), other])
        #expect(removed.rows.map(\.id) == [copy, key] && removed.available == 1)
        #expect(removed.rows.last?.available == false)
        let offline = try page(links: links, shelves: [])
        #expect(offline.rows.map(\.id) == [key, copy] && offline.available == 0)
    }

    @Test("拒绝重复键、超限关联、重复挂载和错误目录索引")
    func ambiguousInput() throws {
        let links = [Sample.project: [key]]
        #expect(throws: Problem.self) { try page(links: [Sample.project: [key, key]]) }
        let overflow = Array(repeating: key, count: PlanArchivePolicy.maxProjectDocuments + 1)
        #expect(throws: Problem.self) { try page(links: [Sample.project: overflow]) }
        let item = local
        #expect(throws: Problem.self) { try page(sources: .all, items: [item, item]) }
        let shared = try page(sources: .all, items: [item, local])
        #expect(shared.rows.count == 1 && shared.rows.first?.source.tasks == 2)
        #expect(throws: Problem.self) { try page(links: links, shelves: [shelf(), shelf()]) }
        #expect(throws: Problem.self) { try page(links: links, shelves: [shelf(docs: [document, document])]) }
        let stale = Library(id: library, name: Sample.library, revision: UUID(), root: Sample.root,
                            documents: [document], folders: [.init(id: UUID(), name: Sample.path)])
        #expect(throws: Problem.self) { try page(links: links, indexes: [library: LibraryIndex(stale)]) }
    }

    @Test("打开前核对挂载路径、权限、版本和唯一原文，任务关联变更仅影响依赖它的行")
    func staleSelection() throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = PlanStore(home: home), other = PlanStore(home: home)
        let version = store.generation
        let snapshots = [CustomerWorkbenchDocuments.Revision(shelf())]
        func check(_ row: OmniProjectDocumentPage.Row, _ current: [Shelf]? = nil) throws {
            try row.checkCurrent(shelves: current ?? [shelf()], store: store, version: version, revisions: snapshots)
        }
        let manual = try #require(page(links: [Sample.project: [key]]).rows.first)
        let shared = try #require(page(links: [Sample.project: [key]], items: [remote]).rows.first)
        let linked = try #require(page(items: [remote]).rows.first)
        let onlyRemote = try #require(page(sources: .all, items: [remote]).rows.first)
        let mixed = try #require(page(sources: .all, items: [remote, local]).rows.first)
        let note = try #require(page(sources: .all, items: [markdown]).rows.first)
        let offline = try #require(page(items: [remote], shelves: []).rows.first)
        try check(manual)
        try check(linked)
        #expect(throws: Problem.self) { try check(offline) }
        for changed in [shelf(version: UUID()), shelf(mode: .readOnly), shelf(root: Sample.root.appending(path: Sample.path)),
                        shelf(id: UUID()), shelf(docs: [second]), shelf(docs: [document, document])] {
            #expect(throws: Problem.self) { try check(manual, [changed]) }
        }
        try other.taskLinks.reserve(id: UUID(), key: key, anchor: nil, title: Sample.task)
        #expect(throws: Problem.self) { try check(linked) }
        #expect(throws: Problem.self) { try check(onlyRemote) }
        try check(manual)
        try check(shared)
        try check(mixed)
        try check(note)
        try other.configure(PlanPreferences(group: .library))
        #expect(throws: Problem.self) { try check(manual) }
        #expect(throws: Problem.self) { try check(note) }
    }
}
