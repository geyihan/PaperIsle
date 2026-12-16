import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("从展开的文件夹新建笔记")
struct FolderPreviewCreationTests {
    private enum Sample {
        static let book = "读书会", parent = "书评", child = "本月", sibling = "往期"
        static let invalidRoot = "paperisle:invalid"
        static let order = LibraryOrder.latest
    }

    private let id = UUID(), revision = UUID()
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let parent: LibraryFolder
    private let child: LibraryFolder
    private let sibling = LibraryFolder(name: Sample.sibling)
    private var scope: Scope { .folder(id, parent.id) }

    init() {
        let group = LibraryFolder(name: Sample.parent)
        parent = group
        child = LibraryFolder(name: Sample.child, parentID: group.id)
    }

    private func shelf(_ mode: AccessMode = .editor, id: UUID? = nil, root: URL? = nil,
                       revision: UUID? = nil, folders: [LibraryFolder]? = nil) -> Shelf {
        let library = Library(id: id ?? self.id, name: Sample.book, revision: revision ?? self.revision,
                              root: root ?? self.root, documents: [], folders: folders ?? [parent, child, sibling])
        return Shelf(library: library, mode: mode)
    }

    private func expanded(_ book: Shelf) throws -> (FolderExpansionState, FolderPreview, LibraryIndex) {
        let index = LibraryIndex(book.library)
        var state = FolderExpansionState()
        state.toggle(child.id, in: scope, shelf: book, index: index)
        let preview = try #require(state.preview(in: scope, shelf: book, index: index, order: Sample.order))
        return (state, preview, index)
    }

    @Test("个人和可编辑库在展开的空子目录新建，不改变父层或带入标签")
    func writableChild() throws {
        for mode in [AccessMode.local, .editor] {
            let book = shelf(mode)
            let (state, preview, index) = try expanded(book)
            let target = try #require(preview.creation(in: book, index: index, scope: scope, state: state))
            #expect(target.shelf.id == id && target.shelf.mode == mode)
            #expect(target.shelf.library.root == root && target.shelf.library.revision == revision)
            #expect(target.folderID == child.id && target.tags.isEmpty)
            #expect(state.expanded(in: scope, shelf: book, index: index) == child.id)
        }
    }

    @Test("只读、示例和非文件根路径均不能从预览新建")
    func unavailableDestination() throws {
        let invalid = try #require(URL(string: Sample.invalidRoot))
        for book in [shelf(.readOnly), shelf(.example), shelf(root: invalid)] {
            let (state, preview, index) = try expanded(book)
            #expect(preview.creation(in: book, index: index, scope: scope, state: state) == nil)
        }
    }

    @Test("后台库、挂载路径、权限、版本或索引变更后拒绝旧新建请求")
    func staleSnapshot() throws {
        let book = shelf()
        let (state, preview, _) = try expanded(book)
        let changed = [shelf(id: UUID()), shelf(root: root.appending(path: UUID().uuidString)),
                       shelf(.local), shelf(.readOnly), shelf(revision: UUID())]
        for live in changed {
            let index = LibraryIndex(live.library)
            #expect(preview.creation(in: live, index: index, scope: scope, state: state) == nil)
        }
        let staleIndex = LibraryIndex(shelf(revision: UUID()).library)
        #expect(preview.creation(in: book, index: staleIndex, scope: scope, state: state) == nil)
    }

    @Test("父层切换、目录移动或移除后不能回落到父目录新建")
    func staleHierarchy() throws {
        let book = shelf()
        let (state, preview, index) = try expanded(book)
        let other = Scope.folder(id, sibling.id)
        #expect(preview.creation(in: book, index: index, scope: other, state: state) == nil)
        var moved = child
        moved.parentID = sibling.id
        for live in [shelf(folders: [parent, sibling, moved]), shelf(folders: [parent, sibling])] {
            let updated = LibraryIndex(live.library)
            #expect(preview.creation(in: live, index: updated, scope: scope, state: state) == nil)
        }
    }

    @Test("收起再展开同一目录时只有新预览可以新建")
    func reopenedPreview() throws {
        let book = shelf()
        let (initial, old, index) = try expanded(book)
        var state = initial
        state.toggle(child.id, in: scope, shelf: book, index: index)
        #expect(old.creation(in: book, index: index, scope: scope, state: state) == nil)
        state.toggle(child.id, in: scope, shelf: book, index: index)
        #expect(old.creation(in: book, index: index, scope: scope, state: state) == nil)
        let fresh = try #require(state.preview(in: scope, shelf: book, index: index, order: Sample.order))
        #expect(fresh.creation(in: book, index: index, scope: scope, state: state)?.folderID == child.id)
    }
}
