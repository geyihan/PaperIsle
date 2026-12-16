import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("知识库逐层浏览")
struct FolderBrowsingTests {
    private typealias Policy = FolderBrowsePolicy
    private typealias Layout = FolderPageLayout
    private enum Sample {
        static let query = "随笔", tag = "待校对"
        static let body = "Cafe\u{301} 随笔"
    }

    private let shelf: Shelf
    private let parent, middle, leaf, empty: LibraryFolder
    private let intro, first, second, nested: Document
    private var library: Library { shelf.library }
    private var root: Scope { .library(shelf.id) }
    private var section: Scope { .folder(shelf.id, parent.id) }
    private var subfolder: Scope { .folder(shelf.id, middle.id) }
    private var deepest: Scope { .folder(shelf.id, leaf.id) }

    init() {
        let a = LibraryFolder(name: "作品")
        let b = LibraryFolder(name: "专栏", parentID: a.id)
        let c = LibraryFolder(name: "春季", parentID: b.id)
        let d = LibraryFolder(name: "归档")
        parent = a
        middle = b
        leaf = c
        empty = d
        intro = Document(title: "总序", body: Sample.body)
        first = Document(title: "A", body: Sample.body, folderID: a.id, position: 1)
        second = Document(title: "B", body: Sample.body, folderID: a.id, position: 0)
        nested = Document(title: "C", body: Sample.body, folderID: c.id, tags: [Sample.tag])
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let book = Library(id: UUID(), name: "文集", revision: UUID(), root: path,
                           documents: [nested, intro, first, second], folders: [c, d, a, b])
        shelf = Shelf(library: book, mode: .readOnly)
    }

    private var settings: LocalState {
        var views = FolderViewPreferences()
        views.setOrder(.manual, in: section)
        return LocalState(folderViews: views, order: .title)
    }

    private func results(_ scope: Scope, query: String = "", filter: LibraryFilter = .init()) -> [UUID] {
        let request = FolderBrowseRequest(surface: .home, scope: scope, query: query, filter: filter, state: settings)
        return Catalogue.entries(shelves: [shelf], state: request.state, scope: scope, query: query,
                                 filter: request.filter).map(\.doc.id)
    }

    @Test("仅有快捷方式的目录可以打开原文，忽略失效、异库及本层已有的文章")
    func shortcutOnlyFolder() {
        var state = settings
        let key = EntryKey(library: shelf.id, document: nested.id)
        state.shortcuts = [
            .init(entry: key, folder: empty.id),
            .init(entry: key, folder: leaf.id),
            .init(entry: .init(library: UUID(), document: intro.id), folder: empty.id),
            .init(entry: .init(library: shelf.id, document: UUID()), folder: empty.id)
        ]
        #expect(state.shortcutEntries(in: shelf, folderID: empty.id).map(\.id) == [key])
        #expect(state.shortcutEntries(in: shelf, folderID: leaf.id).isEmpty)
        #expect(state.shortcutEntries(in: shelf, folderID: nil).isEmpty)
        #expect(results(.folder(shelf.id, empty.id)).isEmpty)
    }

    @Test("根目录和各层只列直属文章，含有下级文章的空中间层不会展开")
    func immediateArticles() {
        #expect(results(root) == [intro.id])
        #expect(results(section, query: "  ") == [second.id, first.id])
        #expect(results(subfolder).isEmpty)
        #expect(results(deepest) == [nested.id])
        #expect(results(.folder(shelf.id, empty.id)).isEmpty)
    }

    @Test("关键字、标签及类型筛选保留递归设置，结束搜索后恢复本层排序")
    func filteredArticles() {
        let recursive = [first.id, second.id, nested.id]
        #expect(results(section, query: Sample.query) == recursive)
        #expect(results(section, filter: LibraryFilter(tag: Sample.tag)) == [nested.id])
        #expect(results(section, filter: LibraryFilter(kind: .note)) == recursive)
        let direct = LibraryFilter(recursive: false)
        #expect(results(section, query: Sample.query, filter: direct) == [first.id, second.id])
        #expect(results(section, filter: direct) == [first.id, second.id])
        #expect(results(section) == [second.id, first.id])
    }

    @Test("全库目录、概览、最近访问及无所属知识库的范围不套用目录偏好")
    func independentSurfaces() {
        let requests: [(BrowserSurface, Scope)] = [(.directory, section), (.overview, root), (.recent, .all),
                                                   (.home, .all), (.home, .saved), (.home, .smart(UUID()))]
        for (surface, scope) in requests {
            let request = FolderBrowseRequest(surface: surface, scope: scope, query: "", filter: .init(), state: settings)
            #expect(!request.layered && request.filter.recursive && request.state.order == .title)
        }
    }

    @Test("卡片计数仅含直属文章，侧栏仍汇总所有下级")
    func directCounts() {
        let index = LibraryIndex(library)
        #expect(index.directCounts == [parent.id: 2, leaf.id: 1])
        #expect(index.counts == [parent.id: 3, middle.id: 1, leaf.id: 1])
        #expect(index.totals == library.documents.count)
        #expect(index.branches[parent.id] == [middle] && index.branches[middle.id] == [leaf])
        #expect(Policy.folderDetail(children: 1, direct: .zero) == "1 个子文件夹")
        #expect(Policy.folderDetail(children: .zero, direct: .zero) == "空文件夹")
    }

    @Test("每次返回一层，在库根和无效父节点停止")
    func parentNavigation() {
        let index = LibraryIndex(library)
        #expect(Policy.parent(of: deepest, in: index) == subfolder)
        #expect(Policy.parent(of: subfolder, in: index) == section)
        #expect(Policy.parent(of: section, in: index) == root)
        for scope in [root, .all, .saved, .smart(UUID()), .folder(shelf.id, UUID())] {
            #expect(Policy.parent(of: scope, in: index) == nil)
        }
        var cycle = parent
        cycle.parentID = cycle.id
        let broken = Library(id: shelf.id, name: library.name, revision: UUID(), root: library.root,
                             documents: [], folders: [cycle, leaf])
        let invalid = LibraryIndex(broken)
        #expect(Policy.parent(of: section, in: invalid) == nil)
        #expect(Policy.parent(of: deepest, in: invalid) == nil)
    }

    @Test("只允许当前目录的文章，不能越级或借用其他知识库的同名位置")
    func articleScope() {
        let entry = Entry(library: library, mode: shelf.mode, doc: nested)
        #expect(Policy.current(entry, in: shelf, scope: deepest)?.id == entry.id)
        for scope in [root, section, subfolder, .all, .saved, .folder(UUID(), leaf.id)] {
            #expect(Policy.current(entry, in: shelf, scope: scope) == nil)
        }
        let top = Entry(library: library, mode: shelf.mode, doc: intro)
        #expect(Policy.current(top, in: shelf, scope: root)?.doc == intro)
    }

    @Test("库身份、路径、版本、权限、正文原始字节或文档位置变化时拒绝旧卡片")
    func staleArticle() {
        let entry = Entry(library: library, mode: shelf.mode, doc: first)
        func changed(id: UUID? = nil, revision: UUID? = nil, path: URL? = nil,
                     mode: AccessMode? = nil, documents: [Document]? = nil) -> Shelf {
            let book = Library(id: id ?? shelf.id, name: library.name, revision: revision ?? library.revision,
                               root: path ?? library.root, documents: documents ?? library.documents, folders: library.folders)
            return Shelf(library: book, mode: mode ?? shelf.mode)
        }
        var composed = first, moved = first
        composed.body = first.body.precomposedStringWithCanonicalMapping
        moved.folderID = leaf.id
        #expect(composed == first && !composed.body.utf8.elementsEqual(first.body.utf8))
        for current in [changed(id: UUID()), changed(revision: UUID()), changed(path: library.root.appending(path: library.name)),
                        changed(mode: .editor), changed(documents: []), changed(documents: [composed]), changed(documents: [moved])] {
            let scope = Scope.folder(current.id, parent.id)
            #expect(Policy.current(entry, in: current, scope: scope) == nil)
        }
    }

    @Test("上次打开子目录时保留旧版可读取的页面标记，切换目录页后清除恢复提示")
    func restoreNestedHome() throws {
        var state = settings
        state.rememberBrowse(deepest, surface: .home)
        #expect(state.lastSurface == .directory && state.lastFolderHome == true)
        let saved = try JSONEncoder().encode(state)
        var restored = try JSONDecoder().decode(LocalState.self, from: saved)
        try restored.validateDiscovery()
        #expect(restored.restoredSurface == .home && restored.lastBrowse == deepest)
        restored.rememberBrowse(section, surface: .directory)
        #expect(restored.restoredSurface == .directory && restored.lastFolderHome == nil)
        restored.rememberBrowse(nil, surface: .home)
        #expect(restored.lastBrowse == nil && restored.lastSurface == nil && restored.restoredSurface == .directory)
    }

    @Test("概览仅限库根，旧浏览提示不会把根目录或最近访问误恢复为子目录")
    func validSurfaces() {
        #expect(BrowserSurface.overview.accepts(root) && !BrowserSurface.overview.accepts(section))
        #expect(BrowserSurface.home.accepts(section) && !BrowserSurface.home.accepts(.saved))
        var state = settings
        state.rememberBrowse(root, surface: .overview)
        #expect(state.lastSurface == .home && state.lastFolderHome == nil)
        state.rememberBrowse(root, surface: .directory)
        state.lastFolderHome = true
        #expect(state.restoredSurface == .directory)
        state.rememberBrowse(.all, surface: .recent)
        #expect(state.restoredSurface == .recent && state.lastFolderHome == nil)
    }

    @Test("卡片达到含列间距的宽度后才换列，列数受卡片数和布局上限约束")
    func cardWidths() {
        for folders in [true, false] {
            let minimum = folders ? Layout.folderWidth : Layout.articleWidth
            let maximum = folders ? Layout.folderColumns : Layout.articleColumns
            let threshold = minimum + Layout.gap + minimum
            func cards(_ width: CGFloat, count: Int = .max) -> Int {
                Layout.columns(width: width, count: count, folders: folders, mode: .cards)
            }
            #expect(cards(threshold - Layout.rule) == Layout.single)
            #expect(cards(threshold) == 2)
            #expect(cards(.greatestFiniteMagnitude) == maximum)
            #expect(cards(.greatestFiniteMagnitude, count: Layout.single) == Layout.single)
        }
    }

    @Test("窗口宽度无效、列表模式和空集合均回退到一列")
    func safeColumns() {
        for width in [CGFloat.nan, .infinity, -.infinity, .zero, -Layout.gap] {
            #expect(Layout.columns(width: width, count: .max, folders: true, mode: .cards) == Layout.single)
        }
        for count in [Int.min, .zero] {
            #expect(Layout.columns(width: .greatestFiniteMagnitude, count: count, folders: false, mode: .cards) == Layout.single)
        }
        #expect(Layout.columns(width: .greatestFiniteMagnitude, count: .max, folders: true, mode: .list) == Layout.single)
    }
}
