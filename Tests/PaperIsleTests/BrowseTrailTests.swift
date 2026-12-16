import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("浏览前进与后退")
struct BrowseTrailTests {
    private enum Sample {
        static let library = "旅行札记", topic = "路线", article = "山居", keyword = "山"
        static let pair = 2
    }
    private let a = BrowseStop.tab(UUID()), b = BrowseStop.tab(UUID()), c = BrowseStop.tab(UUID())
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let folder = LibraryFolder(name: Sample.topic)
    private let id = UUID()

    private func page(query: String = "", reader: EntryKey? = nil) -> BrowsePage {
        BrowsePage(scope: .folder(id, folder.id), surface: .home, query: query, filters: LibraryFilter(),
                   recent: nil, reader: reader, root: root, access: .editor, focus: reader != nil)
    }

    @Test("重复跳转不新增，向后再沿已有位置前进，改道后清除前方记录")
    func branching() {
        var trail = BrowseTrail()
        for stop in [a, b, b, c] { trail.record(stop) }
        #expect(trail.stops == [a, b, c])
        #expect(trail.move(.back) { _ in true } == b)
        trail.record(b)
        #expect(trail.move(.forward) { _ in true } == c)
        _ = trail.move(.back) { _ in true }
        trail.record(a)
        #expect(trail.stops == [a, b, a])
        #expect(trail.destination(.forward) { _ in true } == nil)
    }

    @Test("跨过已关闭标签与重复位置，边界不修改当前位置")
    func missing() {
        var trail = BrowseTrail()
        for stop in [a, c, b, c] { trail.record(stop) }
        #expect(trail.move(.back) { $0 != b } == a)
        #expect(trail.move(.back) { _ in true } == nil)
        #expect(trail.current == a)
        #expect(trail.move(.forward) { $0 == c } == c)
    }

    @Test("恢复过期搜索命中只回结果列表，不能转读另一篇或覆盖前进路线")
    func expiredMatch() {
        let original = page(query: Sample.keyword, reader: EntryKey(library: id, document: UUID()))
        let list = BrowseStop.page(page(query: Sample.keyword))
        var trail = BrowseTrail()
        for stop in [a, .page(original), b] { trail.record(stop) }
        _ = trail.move(.back) { _ in true }
        trail.recover(original, with: .page(page(reader: EntryKey(library: UUID(), document: UUID()))))
        #expect(trail.current == .page(original))
        trail.recover(original, with: list)
        trail.record(list)
        #expect(trail.current == list)
        #expect(trail.move(.forward) { _ in true } == b)
        trail.recover(original, with: list)
        #expect(trail.current == b)
    }

    @Test("输入搜索词只保留最终状态，清空后可以后退到搜索结果")
    func search() {
        var trail = BrowseTrail()
        let start = BrowseStop.page(page())
        let result = BrowseStop.page(page(query: Sample.article))
        trail.record(start)
        trail.record(.page(page(query: Sample.keyword)))
        trail.record(result)
        #expect(trail.stops.count == Sample.pair)
        trail.record(start)
        #expect(trail.move(.back) { _ in true } == result)
        #expect(trail.move(.back) { _ in true } == start)
    }

    @Test("失效目录、移动到其他根的知识库、删除的阅读目标与过长关键词不能还原")
    func validation() {
        let document = Document(title: Sample.article, body: Sample.topic, folderID: folder.id)
        let key = EntryKey(library: id, document: document.id)
        func valid(_ point: BrowsePage, at url: URL, docs: [Document], folders: [LibraryFolder]) -> Bool {
            let library = Library(id: id, name: Sample.library, revision: UUID(), root: url, documents: docs, folders: folders)
            return point.valid(shelves: [Shelf(library: library, mode: .editor)], indexes: [id: LibraryIndex(library)], rules: [])
        }
        let point = page(reader: key)
        #expect(valid(point, at: root, docs: [document], folders: [folder]))
        #expect(!valid(point, at: root, docs: [], folders: [folder]))
        #expect(!valid(point, at: root.appending(path: Sample.topic), docs: [document], folders: [folder]))
        #expect(!valid(page(), at: root, docs: [], folders: []))
        let invalid = String(repeating: Sample.article, count: Policy.maxQuery)
        #expect(!valid(page(query: invalid), at: root, docs: [], folders: [folder]))
    }

    @Test("历史容量有界，淘汰最早位置仍能到达两端")
    func limited() {
        var trail = BrowseTrail()
        trail.record(a)
        for _ in 0..<BrowseTrail.capacity { trail.record(.tab(UUID())) }
        #expect(trail.stops.count == BrowseTrail.capacity)
        #expect(!trail.stops.contains(a))
        #expect(trail.current == trail.stops.last)
        while trail.move(.back, available: { _ in true }) != nil {}
        #expect(trail.current == trail.stops.first)
    }
}
