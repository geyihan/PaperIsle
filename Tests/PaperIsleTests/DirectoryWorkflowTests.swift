import Foundation
import Testing
import IsleCore
@testable import PaperIsle

struct DirectoryWorkflowTests {
    private func library(_ documents: [Document], folders: [LibraryFolder] = []) -> Library {
        Library(id: UUID(), name: "产品", revision: UUID(), root: FileManager.default.temporaryDirectory,
                documents: documents, folders: folders)
    }

    @Test func expandingAndCountingDeepFoldersUsesAllLevels() throws {
        let depth = 2_048
        var folders = [LibraryFolder]()
        for index in 1...depth {
            folders.append(.init(name: "分类 \(index)", parentID: folders.last?.id))
        }
        let root = try #require(folders.first)
        let leaf = try #require(folders.last)
        let a = Document(title: "根目录", body: "", folderID: root.id)
        let b = Document(title: "深层资料", body: "", folderID: leaf.id)
        let source = library([a, b], folders: folders)
        let index = LibraryIndex(source)
        var expanded: Set<Scope> = [.library(source.id)]
        let collapsed = index.visible(in: source.id, expanded: expanded)
        #expect(collapsed.count == 1)
        #expect(collapsed.first?.count == 2)
        expanded.formUnion(folders.map { Scope.folder(source.id, $0.id) })
        let visible = index.visible(in: source.id, expanded: expanded)
        #expect(visible.last?.level == depth)
        #expect(visible.last?.count == 1)
        #expect(visible.map(\.folder) == folders)
        #expect(index.path(to: leaf.id) == folders)
        #expect(index.compactPath(to: leaf.id, limit: 2) == "… / 分类 2047 / 分类 2048")
        let direct = Catalogue.entries(shelves: [.init(library: source, mode: .local)], state: LocalState(),
                                       scope: .folder(source.id, root.id), query: "", filter: .init(recursive: false))
        #expect(direct.map(\.doc.id) == [a.id])
    }

    @Test func dropsKeepRelativeOrderAndRefuseStaleCyclesAndMixedPayloads() throws {
        let a = LibraryFolder(name: "父"), b = LibraryFolder(name: "同级"), c = LibraryFolder(name: "其他")
        let d = LibraryFolder(name: "子", parentID: a.id)
        let siblings = [a.id, b.id, c.id]
        let after = try SiblingOrder.placing([a.id, c.id], by: b.id, after: true, in: siblings)
        #expect(after == [b.id, a.id, c.id])
        #expect(throws: Problem.self) { try SiblingOrder.placing([d.id], by: a.id, after: false, in: siblings) }
        #expect(throws: Problem.self) { try SiblingOrder.placing([b.id], by: b.id, after: true, in: siblings) }
        let source = library([], folders: [a, b, c, d])
        let shelf = Shelf(library: source, mode: .editor)
        let drag = DocumentTransfer(libraryID: source.id, revision: source.revision, ids: [], folderID: a.id)
        if case let .moveFolder(id, parent) = try drag.change(in: shelf, folder: b.id) {
            #expect(id == a.id && parent == b.id)
        } else { Issue.record("拖放没有返回移动目录操作") }
        #expect(throws: Problem.self) { try drag.change(in: shelf, folder: d.id) }
        let stale = DocumentTransfer(libraryID: source.id, revision: UUID(), ids: [], folderID: a.id)
        let mixed = DocumentTransfer(libraryID: source.id, revision: source.revision, ids: [UUID()], folderID: a.id)
        #expect(throws: Problem.self) { try stale.change(in: shelf, folder: b.id) }
        #expect(throws: Problem.self) { try mixed.change(in: shelf, folder: b.id) }
        #expect(throws: Problem.self) { try drag.change(in: .init(library: source, mode: .readOnly), folder: b.id) }
    }

    @Test func smartFolderIntersectsScopeTimeMetadataAndLiveSearch() throws {
        let now = Date()
        let old = try #require(Calendar.current.date(byAdding: .day, value: -92, to: now))
        let doc = Document(title: "年终交接", body: "验收手册", modified: old, tags: ["测试"],
                           attributes: ["项目": "客户A"])
        var current = Document(title: doc.title, body: doc.body, tags: doc.tags, attributes: doc.attributes)
        current.modified = now
        let primary = library([doc, current])
        let secondary = library([doc])
        let shelves = [primary, secondary].map { Shelf(library: $0, mode: .readOnly) }
        let rule = SmartRule(name: "待更新", libraryID: primary.id, query: "验收", tag: "测试",
                             kind: .note, window: .stale, field: "项目", value: "客户")
        try rule.validate()
        var state = LocalState()
        state.rules = [rule]
        let hits = Catalogue.entries(shelves: shelves, state: state, scope: .smart(rule.id), query: "交接")
        #expect(hits.map(\.id) == [EntryKey(library: primary.id, document: doc.id)])
        #expect(Catalogue.entries(shelves: shelves, state: state, scope: .smart(rule.id), query: "新客户").isEmpty)
        #expect(Catalogue.entries(shelves: shelves, state: state, scope: .smart(UUID()), query: "").isEmpty)
        #expect(!ModificationWindow.recent.includes(old, now: now))
        #expect(ModificationWindow.recent.includes(now, now: now))
        #expect(!ModificationWindow.recent.includes(now.addingTimeInterval(1), now: now))
        #expect(throws: Problem.self) { try SmartRule(name: "空").validate() }
        #expect(throws: Problem.self) { try SmartRule(name: "没有属性名", value: "已核对").validate() }
        #expect(throws: Problem.self) { try SmartRule(name: "超长", query: String(repeating: "字", count: Policy.maxQuery + 1)).validate() }
    }

    @Test func replacingAnUnavailableMountAlsoReplacesItsSubscription() throws {
        let old = library([Document(title: "旧库", body: "以前的内容")])
        let replacement = library([Document(title: "新库", body: "更新后的内容")])
        var state = LocalState()
        try state.register(.init(library: old, mode: .readOnly))
        try state.register(.init(library: replacement, mode: .readOnly))
        #expect(state.mounts.map(\.id) == [replacement.id])
        #expect(state.baselines?.map(\.libraryID) == [replacement.id])
        try state.register(.init(library: replacement, mode: .editor))
        #expect(state.baselines?.isEmpty == true)
    }

    @Test func privateNavigationStateSurvivesRelaunchAndRejectsInvalidRules() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let libraryID = UUID(), folder = UUID()
        let scope = Scope.folder(libraryID, folder)
        let key = EntryKey(library: libraryID, document: UUID())
        let rule = SmartRule(name: "待归档", kind: .root)
        var state = LocalState()
        state.pinned = [scope]
        state.openFolders = [.library(libraryID), scope]
        state.shortcuts = [.init(entry: key, folder: folder)]
        state.rules = [rule]
        state.lastBrowse = .smart(rule.id)
        state.presentation = .cards
        try state.save(to: path)
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        #expect(attributes[.posixPermissions] as? Int == Desktop.privateFileMode)
        let read = try LocalState.read(from: path)
        #expect(read.lastBrowse == .smart(rule.id))
        #expect(read.presentation == .cards)
        #expect(read.rules?.first?.kind == .root)
        #expect(read.pinned == state.pinned && read.openFolders == state.openFolders)
        #expect(read.shortcuts == state.shortcuts)
        state.rules = [rule, rule]
        try state.save(to: path)
        #expect(throws: Problem.self) { try LocalState.read(from: path) }
    }
}
