import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("主窗口命令与新建位置")
struct CommandDestinationTests {
    private enum Sample {
        static let library = "读书会"
        static let folder = "选书"
        static let alternate = "待整理"
        static let title = "本月书目"
        static let body = "馆藏目录"
        static let filter = "后台筛选"
        static let tag = "文章标签"
    }

    // Deliberately reuse names, but never infer identity from the display text.
    private struct Book {
        let shelf: Shelf
        let folder = LibraryFolder(name: Sample.folder)
        let alternate = LibraryFolder(name: Sample.alternate)
        let document: Document
        var scope: Scope { .folder(shelf.id, folder.id) }
        var entry: Entry { Entry(library: shelf.library, mode: shelf.mode, doc: document) }

        init(_ mode: AccessMode) {
            let id = UUID()
            let root = FileManager.default.temporaryDirectory.appending(path: id.uuidString)
            document = Document(title: Sample.title, body: Sample.body, folderID: folder.id, tags: [Sample.tag])
            let library = Library(id: id, name: Sample.library, revision: UUID(), root: root,
                                  documents: [document], folders: [folder, alternate])
            shelf = Shelf(library: library, mode: mode)
        }

        @MainActor func writer() -> EditorSession {
            EditorSession(library: shelf.library, document: document, files: [])
        }

        @MainActor func reader() throws -> EditorSession {
            try #require(EditorSession(reading: entry, in: [shelf]))
        }
    }

    private let personal = Book(.local)
    private let background = Book(.editor)
    private let source = Book(.editor)

    private func resolve(_ editor: EditorSession?, shelves: [Shelf], withoutIndex: UUID? = nil) -> CommandDestination {
        let indexes = Dictionary(shelves.filter { $0.id != withoutIndex }.map { ($0.id, LibraryIndex($0.library)) },
                                 uniquingKeysWith: { first, _ in first })
        return CommandDestination.resolve(editor: editor, scope: background.scope, current: background.entry.id,
                                          tag: Sample.filter, shelves: shelves, indexes: indexes)
    }

    private func expectMissing(_ value: CommandDestination) {
        #expect(value.shelf == nil)
        #expect(value.library == nil)
        #expect(value.folderID == nil)
        #expect(value.creation == nil)
    }

    @Test("切换同名跨库标签时，命令跟随当前笔记，回到知识库才恢复筛选标签")
    func switchTabs() throws {
        let shelves = [personal.shelf, source.shelf, background.shelf]
        let one = source.writer(), two = personal.writer()
        var tabs = EditorTabState()
        tabs.open(one)
        tabs.open(two)
        for tab in [one, two, one] {
            tabs.select(tab.id)
            let value = resolve(tabs.active, shelves: shelves)
            let creation = try #require(value.creation)
            #expect(value.shelf?.id == tab.key.library && value.library?.id == tab.key.library)
            #expect(value.folderID == tab.original.folderID)
            #expect(creation.shelf.id == tab.key.library && creation.folderID == tab.original.folderID)
            #expect(creation.tags.isEmpty)
        }
        tabs.select(nil)
        let browser = resolve(tabs.active, shelves: shelves)
        let next = try #require(browser.creation)
        #expect(browser.shelf?.id == background.shelf.id && browser.library?.id == background.shelf.id)
        #expect(browser.folderID == background.folder.id && next.folderID == background.folder.id)
        #expect(next.shelf.id == background.shelf.id && next.tags == [Sample.filter])
    }

    @Test("打开菜单后切换文档或修改保存位置使原发布目标失效")
    func publicationRequiresCurrentTarget() {
        let tab = source.writer()
        let shelves = [source.shelf, background.shelf]
        let before = resolve(tab, shelves: shelves)
        #expect(before.allowsPublication(of: source.shelf, folder: source.folder.id))
        #expect(!before.allowsPublication(of: background.shelf, folder: background.folder.id))
        tab.input.folderID = nil
        let after = resolve(tab, shelves: shelves)
        #expect(!after.allowsPublication(of: source.shelf, folder: source.folder.id))
        #expect(after.allowsPublication(of: source.shelf, folder: nil))
        #expect(!CommandDestination.missing.allowsPublication(of: source.shelf, folder: nil))
    }

    @Test("已保存文章改选目录或根目录时，菜单与新建位置跟随输入")
    func pendingFolder() throws {
        let tab = source.writer()
        let locations: [UUID?] = [source.alternate.id, nil]
        for folder in locations {
            tab.input.folderID = folder
            let value = resolve(tab, shelves: [background.shelf, source.shelf])
            let creation = try #require(value.creation)
            #expect(value.folderID == folder && creation.folderID == folder)
            #expect(creation.shelf.id == source.shelf.id && creation.tags.isEmpty)
            #expect(tab.original.folderID == source.folder.id)
        }
    }

    @Test("未保存的新草稿可切换目标库，先清空旧目录，再采用新库目录")
    func switchedDraft() throws {
        let draft = Document(title: Sample.title, body: Sample.body, folderID: personal.folder.id)
        let tab = EditorSession(library: personal.shelf.library, document: draft, files: [])
        let shelves = [background.shelf, personal.shelf, source.shelf]
        tab.input.libraryID = source.shelf.id
        let root = try #require(resolve(tab, shelves: shelves).creation)
        #expect(root.shelf.id == source.shelf.id && root.folderID == nil)
        tab.input.folderID = source.folder.id
        let value = resolve(tab, shelves: shelves)
        let target = try #require(value.creation)
        #expect(value.library?.id == source.shelf.id && value.folderID == source.folder.id)
        #expect(target.shelf.id == source.shelf.id && target.folderID == source.folder.id && target.tags.isEmpty)
    }

    @Test("已保存文章即使换成有效的另一个可写库也不允许跨库")
    func savedDocumentCannotChangeLibrary() {
        let tab = source.writer()
        tab.input.libraryID = personal.shelf.id
        tab.input.folderID = personal.folder.id
        expectMissing(resolve(tab, shelves: [background.shelf, source.shelf, personal.shelf]))
    }

    @Test("只读与示例标签的菜单指向原文，新建固定到个人库根目录且不继承后台标签")
    func readerUsesPersonalRoot() throws {
        for mode in [AccessMode.readOnly, .example] {
            let book = Book(mode)
            let value = resolve(try book.reader(), shelves: [background.shelf, book.shelf, personal.shelf])
            let creation = try #require(value.creation)
            #expect(value.shelf?.id == book.shelf.id && value.library?.id == book.shelf.id)
            #expect(value.folderID == book.folder.id)
            #expect(creation.shelf.id == personal.shelf.id && creation.folderID == nil && creation.tags.isEmpty)
        }
    }

    @Test("没有唯一的个人库时仍能查看只读库，禁止向其他可写库新建")
    func missingPersonalShelf() throws {
        let book = Book(.readOnly)
        let reader = try book.reader()
        let base = [background.shelf, book.shelf]
        for shelves in [base, base + [personal.shelf, Book(.local).shelf]] {
            let value = resolve(reader, shelves: shelves)
            #expect(value.library?.id == book.shelf.id && value.folderID == book.folder.id)
            #expect(value.creation == nil)
        }
    }

    @Test("写作库卸载、标识重复或撤销写权时不回落到后台库")
    func staleShelf() {
        let tab = source.writer()
        let base = [background.shelf, personal.shelf]
        let revoked = Shelf(library: source.shelf.library, mode: .readOnly)
        for shelves in [base, base + [source.shelf, source.shelf], base + [revoked]] {
            expectMissing(resolve(tab, shelves: shelves))
        }
    }

    @Test("同一库标识和版本被挂载到不同路径时拒绝命令")
    func replacedRoot() {
        let old = source.shelf.library
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let other = Library(id: old.id, name: old.name, revision: old.revision, root: path,
                            documents: old.documents, folders: old.folders)
        let replacement = Shelf(library: other, mode: source.shelf.mode)
        expectMissing(resolve(source.writer(), shelves: [background.shelf, replacement, personal.shelf]))
    }

    @Test("缺少当前目录索引或误用了后台库的同名目录标识时停止")
    func staleFolder() {
        let tab = source.writer()
        let shelves = [source.shelf, background.shelf, personal.shelf]
        expectMissing(resolve(tab, shelves: shelves, withoutIndex: source.shelf.id))
        tab.input.folderID = background.folder.id
        expectMissing(resolve(tab, shelves: shelves))
    }

    @Test("原文已失效的写作标签暂停发送命令，原文恢复后重新解析")
    func staleSource() {
        let tab = source.writer()
        let shelves = [source.shelf, background.shelf, personal.shelf]
        tab.checkSource(in: nil)
        expectMissing(resolve(tab, shelves: shelves))
        tab.checkSource(in: source.shelf.library)
        #expect(resolve(tab, shelves: shelves).creation?.shelf.id == source.shelf.id)
    }

    @Test("全局浏览保留选中文档的库与筛选标签，不继承选中文档的目录")
    func globalBrowser() throws {
        let shelves = [personal.shelf, source.shelf]
        let indexes = Dictionary(uniqueKeysWithValues: shelves.map { ($0.id, LibraryIndex($0.library)) })
        let selections: [EntryKey?] = [source.entry.id, nil]
        for current in selections {
            let value = CommandDestination.resolve(editor: nil, scope: .all, current: current, tag: Sample.filter,
                                                   shelves: shelves, indexes: indexes)
            let creation = try #require(value.creation)
            #expect(value.shelf == nil && value.folderID == nil)
            #expect(value.library?.id == current?.library)
            #expect(creation.shelf.id == (current?.library ?? personal.shelf.id))
            #expect(creation.folderID == nil && creation.tags == [Sample.filter])
        }
    }
}
