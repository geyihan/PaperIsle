import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("知识库首页常用入口")
struct LibraryHomePreferencesTests {
    private enum Sample {
        static let library = "读书摘录", folder = "阅读", child = "待整理"
        static let title = "笔记", body = "正文"
        static let sections = "homeSections", libraryKey = "library", hidden = "hidden", unknown = "invalid"
    }

    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let id = UUID(), other = UUID()
    private let parent: LibraryFolder, child: LibraryFolder
    private let older = Document(title: Sample.title, body: Sample.body, modified: .distantPast)
    private let nested: Document

    init() {
        let top = LibraryFolder(name: Sample.folder)
        let inner = LibraryFolder(name: Sample.child, parentID: top.id)
        parent = top
        child = inner
        nested = Document(title: Sample.title, body: Sample.body, modified: .now, folderID: inner.id)
    }

    private var state: LocalState {
        LocalState(favorites: [EntryKey(library: id, document: nested.id), EntryKey(library: id, document: UUID()),
                               EntryKey(library: other, document: older.id)],
                   pinned: [.folder(other, parent.id), .folder(id, child.id), .folder(id, UUID()), .folder(id, parent.id)])
    }

    private func shelf(_ mode: AccessMode = .editor, library: UUID? = nil, documents: [Document]? = nil) -> Shelf {
        let source = Library(id: library ?? id, name: Sample.library, revision: UUID(), root: root,
                             documents: documents ?? [older, nested], folders: [parent, child])
        return Shelf(library: source, mode: mode)
    }

    private func links(_ book: Shelf, _ options: LocalState? = nil) -> LibraryHomeLinks {
        LibraryHomeLinks(shelf: book, index: LibraryIndex(book.library), state: options ?? state)
    }

    @Test("常用文件夹沿用置顶顺序，跨库同标识、已删目录和失效收藏不混入")
    func membership() {
        let value = links(shelf())
        #expect(value.sections == [.folders, .recent, .favorites])
        #expect(value.folders.map(\.id) == [child.id, parent.id])
        #expect(value.articles(in: .favorites).map(\.doc.id) == [nested.id])
        #expect(value.articles(in: .folders).isEmpty)
        let second = links(shelf(library: other))
        #expect(second.folders.map(\.id) == [parent.id])
        #expect(second.articles(in: .favorites).map(\.doc.id) == [older.id])
    }

    @Test("最近编辑按本库全部已保存文章更新时间截断，不跟随访问记录或目录排序")
    func recent() {
        let docs = (.zero...LibraryHomeLinks.recentLimit).map { offset in
            Document(title: Sample.title, body: Sample.body, modified: Date(timeIntervalSinceReferenceDate: Double(offset)),
                     folderID: offset.isMultiple(of: 2) ? nil : child.id)
        }
        var options = LocalState(order: .oldest)
        options.recordVisit(EntryKey(library: id, document: docs[docs.startIndex].id))
        let expected = docs.reversed().prefix(LibraryHomeLinks.recentLimit).map(\.id)
        for mode in [AccessMode.editor, .local] {
            let value = links(shelf(mode, documents: docs), options)
            #expect(value.sections == [.recent])
            #expect(value.articles(in: .recent).map(\.doc.id) == expected)
        }
    }

    @Test("只读和示例库可用常用及收藏，无法启用最近编辑")
    func readOnly() {
        for mode in [AccessMode.readOnly, .example] {
            let book = shelf(mode)
            var options = state
            options.setHomeVisible(true, section: .recent, in: book)
            #expect(!options.homeVisible(.recent, in: book))
            let value = links(book, options)
            #expect(value.sections == [.folders, .favorites])
            #expect(value.articles(in: .recent).isEmpty)
            #expect(value.articles(in: .favorites).map(\.mode) == [mode])
        }
    }

    @Test("空数据、索引滞后和全部隐藏时不显示入口")
    func hidden() {
        #expect(links(shelf(documents: []), LocalState()).sections.isEmpty)
        let book = shelf()
        let invalid = LibraryHomeLinks(shelf: book, index: LibraryIndex(shelf().library), state: state)
        #expect(invalid.sections.isEmpty && invalid.folders.isEmpty && invalid.favorites.isEmpty)
        var options = state
        for section in LibraryHomeSection.allCases {
            options.setHomeVisible(false, section: section, in: book)
        }
        let value = links(book, options)
        #expect(value.sections.isEmpty && value.articles(in: .favorites).isEmpty)
    }

    @Test("按库独立保存显隐，恢复默认后移除可选字段，置顶和收藏不变")
    func roundTrip() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = shelf(), second = shelf(library: other)
        var options = state
        try options.save(to: root)
        let legacy = try LocalState.read(from: root)
        #expect(legacy.homeSections == nil && legacy.homeVisible(.folders, in: book))
        options.setHomeVisible(false, section: .folders, in: book)
        options.setHomeVisible(false, section: .favorites, in: second)
        try options.save(to: root)
        var restored = try LocalState.read(from: root)
        #expect(links(book, restored).sections == [.recent, .favorites])
        #expect(links(second, restored).sections == [.folders, .recent])
        restored.setHomeVisible(true, section: .folders, in: book)
        restored.setHomeVisible(true, section: .favorites, in: second)
        #expect(restored.homeSections == nil)
        #expect(restored.favorites == options.favorites)
        #expect(restored.pinned == options.pinned)
    }

    @Test("无效枚举和重复记录逐条忽略，超限或错误格式不影响挂载与收藏")
    func invalidPreferences() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var options = state
        options.mounts = [shelf().mount]
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(options)) as? [String: Any])
        func record(_ values: [String]) -> [String: Any] { [Sample.libraryKey: id.uuidString, Sample.hidden: values] }
        let hidden = LibraryHomeSection.folders.rawValue
        let valid = record([hidden])
        json[Sample.sections] = [NSNull(), record([Sample.unknown]), record([hidden, hidden]), valid,
                                 record([LibraryHomeSection.favorites.rawValue])] as [Any]
        try JSONSerialization.data(withJSONObject: json).write(to: root)
        let restored = try LocalState.read(from: root)
        #expect(links(shelf(), restored).sections == [.recent, .favorites])
        let oversized = Array(repeating: valid, count: LibraryHomePreferences.limit + 1)
        for invalid in [oversized, Sample.unknown] as [Any] {
            json[Sample.sections] = invalid
            try JSONSerialization.data(withJSONObject: json).write(to: root)
            let fallback = try LocalState.read(from: root)
            #expect(fallback.homeVisible(.folders, in: shelf()))
            #expect(fallback.mounts == options.mounts && fallback.favorites == options.favorites)
        }
    }

    @Test("达到上限时保留最近调整过的库")
    func bounded() {
        var preferences = LibraryHomePreferences()
        preferences.setShown(false, section: .folders, in: id)
        for _ in .zero..<LibraryHomePreferences.limit {
            preferences.setShown(false, section: .favorites, in: UUID())
        }
        #expect(preferences.shown(.folders, in: id))
    }
}
