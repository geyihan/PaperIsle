import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("逐层浏览的本机偏好")
struct FolderViewPreferencesTests {
    private let library = UUID(), otherLibrary = UUID(), folder = UUID()
    private var root: Scope { .library(library) }
    private var child: Scope { .folder(library, folder) }
    private var other: Scope { .folder(otherLibrary, folder) }
    private var settings: URL { FileManager.default.temporaryDirectory.appending(path: UUID().uuidString) }

    @Test("根目录、子目录和不同库中的同标识目录分别记忆，重新读取时保留全局排序")
    func roundTrip() throws {
        let file = settings
        defer { try? FileManager.default.removeItem(at: file) }
        var state = LocalState()
        #expect(state.folderView(in: child) == .cards && state.folderOrder(in: child) == .latest)
        var views = FolderViewPreferences()
        views.setView(.list, in: root)
        views.setOrder(.manual, in: child)
        views.setOrder(.title, in: other)
        views.setView(.list, in: other)
        state.order = .oldest
        state.folderViews = views
        state.lastBrowse = child
        state.lastSurface = .directory
        state.lastFolderHome = true
        try state.save(to: file)
        var restored = try LocalState.read(from: file)
        #expect(restored.lastFolderHome == true && restored.lastSurface == .directory && restored.lastBrowse == child)
        #expect(restored.folderView(in: root) == .list && restored.folderOrder(in: root) == .oldest)
        #expect(restored.folderView(in: child) == .cards && restored.folderOrder(in: child) == .manual)
        #expect(restored.folderView(in: other) == .list && restored.folderOrder(in: other) == .title)
        restored.order = .sources
        #expect(restored.folderOrder(in: root) == .sources && restored.folderOrder(in: child) == .manual)
        restored.forgetFolderViews(library: library)
        #expect(restored.folderView(in: root) == .cards && restored.folderOrder(in: child) == .sources)
        #expect(restored.folderOrder(in: other) == .title)
        restored.forgetFolderViews(library: otherLibrary)
        #expect(restored.folderViews == nil && restored.order == .sources)
    }

    @Test("搜索与全库目录沿用原排序，全部、收藏和智能文件夹不写入浏览偏好")
    func catalogueIsIndependent() {
        var views = FolderViewPreferences()
        for scope in [Scope.all, .saved, .smart(UUID())] {
            views.setView(.list, in: scope)
            views.setOrder(.manual, in: scope)
        }
        #expect(views.isEmpty)
        views.setOrder(.oldest, in: child)
        let a = Document(title: "A", body: "笔记", modified: .now, folderID: folder)
        let b = Document(title: "B", body: "笔记", modified: .distantPast, folderID: folder)
        let book = Library(id: library, name: "手记", revision: UUID(), root: settings,
                           documents: [b, a], folders: [LibraryFolder(id: folder, name: "日记")])
        let shelf = Shelf(library: book, mode: .readOnly)
        let state = LocalState(folderViews: views, order: .title)
        for scope in [Scope.all, root, child] {
            for query in ["", a.body] {
                let entries = Catalogue.entries(shelves: [shelf], state: state, scope: scope, query: query)
                #expect(entries.map(\.doc.id) == [a.id, b.id])
            }
        }
    }

    @Test("兼容没有浏览偏好的旧设置，恢复标记、无效枚举和超限记录不影响挂载及收藏")
    func malformedPreferences() throws {
        let file = settings
        defer { try? FileManager.default.removeItem(at: file) }
        let mount = Mount(id: library, path: file.path, mode: .readOnly)
        let key = EntryKey(library: library, document: UUID())
        let state = LocalState(mounts: [mount], favorites: [key], order: .title)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        json.removeValue(forKey: "lastFolderHome")
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let legacy = try LocalState.read(from: file)
        #expect(legacy.lastFolderHome == nil && legacy.folderViews == nil)

        var views = FolderViewPreferences()
        views.setView(.list, in: child)
        let encoded = try JSONEncoder().encode(views)
        let rows = try #require(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        let valid = try #require(rows.first)
        var badView = valid, badOrder = valid, smart = valid, duplicate = valid
        badView["view"] = "unknown"
        badOrder["order"] = "unknown"
        smart["scope"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Scope.smart(UUID())))
        duplicate["order"] = LibraryOrder.manual.rawValue
        json["lastFolderHome"] = "true"
        json["folderViews"] = [NSNull(), badView, badOrder, smart, valid, duplicate] as [Any]
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        let recovered = try LocalState.read(from: file)
        #expect(recovered.mounts == [mount] && recovered.favorites == [key])
        #expect(recovered.lastFolderHome == nil && recovered.folderViews == views)

        let oversized = Array(repeating: valid, count: FolderViewPreferences.limit + 1)
        for invalid in [oversized, "unexpected"] as [Any] {
            json["folderViews"] = invalid
            try JSONSerialization.data(withJSONObject: json).write(to: file)
            let fallback = try LocalState.read(from: file)
            #expect(fallback.mounts == [mount] && fallback.favorites == [key])
            #expect(fallback.folderView(in: child) == .cards && fallback.folderOrder(in: child) == .title)
        }
    }

    @Test("达到上限时保留最近修改的目录，恢复卡片模式不清除单独选择的排序")
    func boundedHistory() throws {
        var views = FolderViewPreferences()
        let folders = (.zero..<FolderViewPreferences.limit).map { _ in Scope.folder(library, UUID()) }
        let first = try #require(folders.first), second = try #require(folders.dropFirst().first)
        for scope in folders { views.setView(.list, in: scope) }
        views.setOrder(.title, in: first)
        views.setView(.list, in: root)
        #expect(views.view(in: first) == .list && views.view(in: second) == .cards)
        views.setView(.cards, in: first)
        #expect(views.order(in: first) == .title && views.view(in: first) == .cards)
        #expect(try JSONDecoder().decode(FolderViewPreferences.self, from: JSONEncoder().encode(views)) == views)
    }
}
