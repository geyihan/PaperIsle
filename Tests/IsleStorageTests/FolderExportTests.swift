import Foundation
import Testing
import IsleCore
@testable import IsleStorage

struct FolderExportTests {
    private let fs = FileManager.default

    private struct Tree {
        let parent: LibraryFolder
        let root: LibraryFolder
        let section: LibraryFolder
        let leaf: LibraryFolder
        let empty: LibraryFolder
        let sibling: LibraryFolder

        init() {
            parent = LibraryFolder(name: "内部部门", profile: FolderProfile(summary: "保密说明", owner: "内部负责人"))
            root = LibraryFolder(name: "手册", parentID: parent.id, profile: FolderProfile(summary: "使用说明"))
            section = LibraryFolder(name: "安装", parentID: root.id)
            leaf = LibraryFolder(name: "配置", parentID: section.id)
            empty = LibraryFolder(name: "待补充", parentID: section.id)
            sibling = LibraryFolder(name: "内部草案", parentID: parent.id, profile: FolderProfile(summary: "旁支说明"))
        }

        var shareRoot: LibraryFolder {
            var copy = root
            copy.parentID = nil
            return copy
        }
    }

    private func withTree(_ test: (URL, Tree, Library) throws -> Void) throws {
        let dir = fs.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fs.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: dir) }
        let tree = Tree()
        var library = try LibraryStore.create(at: dir.appending(path: "原库"), name: "公司内部知识库")
        for folder in [tree.parent, tree.root, tree.section, tree.leaf, tree.empty, tree.sibling] {
            library = try LibraryStore.organize(.create(folder), in: library)
        }
        try test(dir, tree, library)
    }

    private func manifest(_ library: Library) throws -> Data {
        try Data(contentsOf: library.root.appending(path: Policy.manifest))
    }

    @Test func implicitAndExplicitFullSharesKeepEmptyFoldersAndHideTheOuterTree() throws {
        try withTree { dir, tree, base in
            let shared = dir.appending(path: "通用.txt")
            let secret = dir.appending(path: "仅供内部.txt")
            try "共用原件".write(to: shared, atomically: true, encoding: .utf8)
            try "未选中的原件".write(to: secret, atomically: true, encoding: .utf8)
            let outside = Document(title: "内部文档", body: "草案", folderID: tree.sibling.id)
            let page = Document(title: "步骤", body: "内容", folderID: tree.leaf.id, tags: ["安装"])
            let index = Document(title: "目录", body: "[[步骤]]", folderID: tree.root.id, attributes: ["状态": "发布"])
            var library = try LibraryStore.save(outside, in: base, importing: [shared, secret])
            library = try LibraryStore.save(page, in: library, importing: [shared])
            library = try LibraryStore.save(index, in: library)
            let before = try manifest(library)
            let implicit = try LibraryStore.exportFolder(tree.root.id, from: library, to: dir.appending(path: "完整"))
            let explicit = try LibraryStore.exportFolder(tree.root.id, from: library, to: dir.appending(path: "全选"),
                                                         including: [page.id, index.id])
            #expect(implicit.id != explicit.id)
            for copy in [implicit, explicit] {
                let reopened = try LibraryStore.load(at: copy.root)
                #expect(reopened.id != library.id && reopened.revision != library.revision)
                #expect(reopened.name == tree.root.name)
                #expect(reopened.folders == [tree.shareRoot, tree.section, tree.leaf, tree.empty])
                #expect(reopened.documents == library.documents.filter { $0.id != outside.id })
                #expect(reopened.documents == copy.documents && reopened.folders == copy.folders)
                #expect(reopened.documents.first?.references[page.title] == page.id)
                let data = try manifest(copy)
                let record = try JSONDecoder().decode(LibraryFormat.Manifest.self, from: data)
                #expect(record.schema == Policy.enrichedSchema)
                #expect(record.folderRecovery == nil)
                let text = String(decoding: data, as: UTF8.self)
                for omitted in [library.name, library.id.uuidString, tree.parent.name, tree.sibling.name,
                                tree.parent.id.uuidString, tree.sibling.id.uuidString, "保密说明", "内部负责人",
                                "旁支说明", outside.title, secret.lastPathComponent] {
                    #expect(!text.contains(omitted))
                }
                let files = try fs.contentsOfDirectory(atPath: copy.root.appending(path: Policy.originals).path)
                #expect(files == record.documents.flatMap(\.sources).map { $0.path }.map { ($0 as NSString).lastPathComponent })
                let source = try #require(copy.documents.flatMap(\.sources).first)
                let url = try LibraryStore.sourceURL(source, in: copy)
                #expect(try Data(contentsOf: url) == Data(contentsOf: shared))
            }
            #expect(try manifest(library) == before)
        }
    }

    @Test func partialShareStopsAtTheChosenRootAndOrdinarySelectionKeepsAncestors() throws {
        try withTree { dir, tree, base in
            let file = dir.appending(path: "排除.txt")
            try "不在选集内".write(to: file, atomically: true, encoding: .utf8)
            let excluded = Document(title: "说明", body: "说明正文", folderID: tree.root.id)
            let kept = Document(title: "示例", body: "[[说明]]", folderID: tree.leaf.id)
            var library = try LibraryStore.save(excluded, in: base, importing: [file])
            library = try LibraryStore.save(kept, in: library)
            let partial = try LibraryStore.exportFolder(tree.root.id, from: library, to: dir.appending(path: "部分"),
                                                        including: [kept.id])
            let copy = try LibraryStore.load(at: partial.root)
            #expect(copy.folders == [tree.shareRoot, tree.section, tree.leaf])
            #expect(copy.documents.map(\.id) == [kept.id])
            #expect(copy.documents.first?.references[excluded.title] == excluded.id)
            let originals = try fs.contentsOfDirectory(atPath: partial.root.appending(path: Policy.originals).path)
            let pages = try fs.contentsOfDirectory(atPath: partial.root.appending(path: LibraryFormat.wiki).path)
            #expect(originals.isEmpty && pages.count == 1)
            let selection = try LibraryStore.export(library, to: dir.appending(path: "选集"), including: [kept.id])
            #expect(selection.name == library.name)
            #expect(selection.folders == [tree.parent, tree.root, tree.section, tree.leaf])
            #expect(selection.documents == copy.documents)
        }
    }

    @Test func anEmptyBranchCanBeSharedAsAnEditableTemplate() throws {
        try withTree { dir, tree, base in
            let outside = Document(title: "外部", body: "简介", folderID: tree.root.id)
            let library = try LibraryStore.save(outside, in: base)
            let implicit = try LibraryStore.exportFolder(tree.section.id, from: library, to: dir.appending(path: "空树"))
            let explicit = try LibraryStore.exportFolder(tree.section.id, from: library, to: dir.appending(path: "空选"),
                                                         including: [])
            var section = tree.section
            section.parentID = nil
            for copy in [implicit, explicit] {
                let reopened = try LibraryStore.load(at: copy.root)
                #expect(reopened.documents.isEmpty)
                #expect(reopened.folders == [section, tree.leaf, tree.empty])
                let record = try JSONDecoder().decode(LibraryFormat.Manifest.self, from: manifest(copy))
                #expect(record.schema == Policy.organizationSchema)
                let note = Document(title: "新内容", body: "独立修改", folderID: tree.leaf.id)
                let updated = try LibraryStore.save(note, in: reopened)
                #expect(updated.documents.map(\.id) == [note.id])
            }
            #expect(try LibraryStore.load(at: library.root).documents == library.documents)
        }
    }

    @Test func invalidSelectionsAndStaleSnapshotsCannotCreateAnExport() throws {
        try withTree { dir, tree, base in
            let inside = Document(title: "已选", body: "资料", folderID: tree.leaf.id)
            let outside = Document(title: "旁支", body: "资料", folderID: tree.sibling.id)
            let stale = try LibraryStore.save(inside, in: base)
            let library = try LibraryStore.save(outside, in: stale)
            let before = try manifest(library)
            let target = dir.appending(path: "不可写出")
            let selections: [Set<UUID>] = [[], [outside.id], [inside.id, outside.id], [UUID()]]
            for ids in selections {
                #expect(throws: Problem.self) {
                    try LibraryStore.exportFolder(tree.root.id, from: library, to: target, including: ids)
                }
            }
            #expect(throws: Problem.self) { try LibraryStore.exportFolder(UUID(), from: library, to: target) }
            #expect(throws: Problem.self) { try LibraryStore.exportFolder(tree.root.id, from: stale, to: target) }
            #expect(!fs.fileExists(atPath: target.path))
            let nested = library.root.appending(path: "库内位置")
            #expect(throws: Problem.self) { try LibraryStore.exportFolder(tree.root.id, from: library, to: nested) }
            #expect(!fs.fileExists(atPath: nested.path))
            let prior = try LibraryStore.create(at: target, name: "已有副本")
            let original = try manifest(prior)
            #expect(throws: Problem.self) { try LibraryStore.exportFolder(tree.root.id, from: library, to: target) }
            #expect(try manifest(prior) == original)
            #expect(try manifest(library) == before)
        }
    }
}
