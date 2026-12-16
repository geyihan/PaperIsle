import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("文件夹页批量整理")
struct FolderBatchSelectionTests {
    private enum Sample {
        static let book = "书稿", child = "校对", next = "排版", nested = "插图"
        static let title = "待办", tag = "编辑", body = "正文"
        static let order = LibraryOrder.latest
    }

    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let id = UUID(), revision = UUID()
    private let child: LibraryFolder, nested: LibraryFolder
    private let next = LibraryFolder(name: Sample.next)
    private let first = Document(title: Sample.title, body: Sample.body, tags: [Sample.tag])
    private let second = Document(title: Sample.title, body: Sample.body)
    private let inner: Document, deep: Document
    private var scope: Scope { .library(id) }

    init() {
        let group = LibraryFolder(name: Sample.child)
        let subgroup = LibraryFolder(name: Sample.nested, parentID: group.id)
        child = group
        nested = subgroup
        inner = Document(title: Sample.title, body: Sample.body, folderID: group.id)
        deep = Document(title: Sample.title, body: Sample.body, folderID: subgroup.id)
    }

    private func shelf(_ mode: AccessMode = .editor, id: UUID? = nil, root: URL? = nil,
                       revision: UUID? = nil, documents: [Document]? = nil) -> Shelf {
        let library = Library(id: id ?? self.id, name: Sample.book, revision: revision ?? self.revision,
                              root: root ?? self.root, documents: documents ?? [first, second, inner, deep],
                              folders: [child, nested, next])
        return Shelf(library: library, mode: mode)
    }

    private func entry(_ doc: Document, in book: Shelf? = nil) -> Entry {
        let source = book ?? shelf()
        return Entry(library: source.library, mode: source.mode, doc: doc)
    }

    private func batch(_ book: Shelf) throws -> FolderBatchSelection {
        let index = LibraryIndex(book.library)
        let page = try #require(FolderBatchSelection.Page(shelf: book, index: index, scope: scope))
        var state = FolderExpansionState()
        state.toggle(child.id, in: scope, shelf: book, index: index)
        let preview = try #require(state.preview(in: scope, shelf: book, index: index, order: Sample.order))
        return FolderBatchSelection(page: page, preview: preview)
    }

    private func all(_ book: Shelf) throws -> FolderBatchSelection {
        var result = try batch(book)
        let ok = result.toggleAll(direct: [entry(first, in: book), entry(second, in: book)],
                                  expanded: [entry(inner, in: book)])
        #expect(ok)
        return result
    }

    @Test("全选只涵盖本层和当前展开的直属文章，重复全选清空")
    func selectAll() throws {
        let book = shelf()
        var result = try all(book)
        #expect(result.ids == [first.id, second.id, inner.id])
        let cleared = result.toggleAll(direct: [entry(first), entry(second)], expanded: [entry(inner)])
        #expect(cleared && result.ids.isEmpty)
        #expect(!result.permits(.move, in: book, index: LibraryIndex(book.library), scope: scope, preview: result.preview))
    }

    @Test("跨展开区向上连续勾选按页面顺序计算，单击其中一篇只取消它")
    func selectRange() throws {
        var result = try batch(shelf())
        let visible = [entry(second), entry(first)], expanded = [entry(inner)]
        let start = result.toggle(entry(first), from: nil, extending: false, direct: visible, expanded: expanded)
        let end = result.toggle(entry(inner), from: result.preview, extending: true, direct: visible, expanded: expanded)
        #expect(start && end && result.ids == [first.id, second.id, inner.id])
        let removed = result.toggle(entry(second), from: nil, extending: false, direct: visible, expanded: expanded)
        #expect(removed && result.ids == [first.id, inner.id])
    }

    @Test("收起和重新展开不保留隐藏选择，过期预览不能再次勾选")
    func removeHidden() throws {
        var result = try all(shelf())
        let old = result.preview
        result.changePreview(nil)
        #expect(result.ids == [first.id, second.id])
        result.changePreview(try batch(shelf()).preview)
        let stale = result.toggle(entry(inner), from: old, extending: false, direct: [], expanded: [])
        #expect(!stale && result.ids == [first.id, second.id])
    }

    @Test("重复标识、孙级文章、跨库同标识和错误的显示层都不能部分覆盖已选集")
    func rejectInvalidRows() throws {
        var result = try all(shelf())
        let original = result.ids
        let other = entry(first, in: shelf(id: UUID()))
        for rows in [[entry(first), entry(first)], [entry(deep)], [entry(inner)], [other]] {
            let accepted = result.toggleAll(direct: rows, expanded: [])
            #expect(!accepted && result.ids == original)
        }
    }

    @Test("只读及示例库只允许分享选集，拒绝移动、标签和拖动")
    func readOnly() throws {
        for mode in [AccessMode.readOnly, .example] {
            let book = shelf(mode)
            let value = try all(book)
            let index = LibraryIndex(book.library)
            #expect(value.permits(.share, in: book, index: index, scope: scope, preview: value.preview))
            for action in [FolderBatchSelection.Action.move, .addTags, .removeTags] {
                #expect(!value.permits(action, in: book, index: index, scope: scope, preview: value.preview))
            }
            #expect(value.dragIDs(for: entry(first, in: book), from: nil).isEmpty)
        }
    }

    @Test("挂载或版本更换、文章被移走或删除、索引不匹配和父层切换都拒绝整批命令")
    func staleTarget() throws {
        let original = shelf()
        let value = try all(original)
        var moved = inner
        moved.folderID = next.id
        let invalid = [shelf(.readOnly), shelf(.local), shelf(id: UUID()), shelf(revision: UUID()),
                       shelf(root: root.appending(path: UUID().uuidString)),
                       shelf(documents: [first, second, moved]), shelf(documents: [first, second])]
        for book in invalid {
            let index = LibraryIndex(book.library)
            #expect(!value.permits(.share, in: book, index: index, scope: scope, preview: value.preview))
        }
        let index = LibraryIndex(original.library)
        let stale = LibraryIndex(shelf(revision: UUID()).library)
        #expect(!value.permits(.move, in: original, index: stale, scope: scope, preview: value.preview))
        #expect(!value.permits(.addTags, in: original, index: index, scope: .folder(id, child.id), preview: value.preview))
        #expect(!value.permits(.removeTags, in: original, index: index, scope: scope, preview: nil))
    }

    @Test("拖动已勾选的预览文章携带整组，未勾选的文章仅移动自身")
    func dragGroup() throws {
        let book = shelf()
        var value = try all(book)
        let removed = value.toggle(entry(second), from: nil, extending: false, direct: [], expanded: [])
        let ids = value.dragIDs(for: entry(inner), from: value.preview)
        #expect(removed && ids == [first.id, inner.id])
        #expect(value.dragIDs(for: entry(second), from: nil) == [second.id])
        let transfer = DocumentTransfer(libraryID: book.id, revision: book.library.revision, ids: ids)
        let change = try transfer.change(in: book, folder: next.id)
        guard case .moveDocuments(let group, let folder) = change else {
            Issue.record("拖动应生成文档移动")
            return
        }
        #expect(group == ids && folder == next.id)
        #expect(throws: Problem.self) { try transfer.change(in: self.shelf(revision: UUID()), folder: next.id) }
        #expect(throws: Problem.self) { try transfer.change(in: self.shelf(id: UUID()), folder: next.id) }
    }

    @Test("个人库与编辑库批量移动和增减标签沿用目录操作，选中标识不混入其他文章")
    func organizationActions() throws {
        for mode in [AccessMode.local, .editor] {
            let book = shelf(mode)
            let index = LibraryIndex(book.library)
            let value = try all(book)
            for action in [FolderBatchSelection.Action.move, .addTags, .removeTags] {
                #expect(value.permits(action, in: book, index: index, scope: scope, preview: value.preview))
            }
            let add = try OrganizationAction.addTags(value.ids).change(in: book.library, text: Sample.tag, destination: nil)
            let remove = try OrganizationAction.removeTags(value.ids).change(in: book.library, text: Sample.tag, destination: nil)
            guard case .addTags(let added, let a) = add, case .removeTags(let removed, let b) = remove else {
                Issue.record("应生成增减标签操作")
                return
            }
            #expect(added == value.ids && removed == value.ids && a == [Sample.tag] && b == [Sample.tag])
        }
    }
}
