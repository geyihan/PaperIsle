import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("目录滚动位置")
struct FolderScrollMemoryTests {
    private typealias Memory = FolderScrollMemory
    private enum Sample {
        static let width: CGFloat = 640
        static let page: CGFloat = 320
        static let content: CGFloat = 2160
        static let parent: CGFloat = 936
        static let child: CGFloat = 172
        static let viewport = CGSize(width: width, height: page)
    }

    private let id = UUID()
    private let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let child = LibraryFolder(name: "读书会")
    private let memory = Memory()

    private func shelf(_ mode: AccessMode = .editor, id: UUID? = nil, root: URL? = nil) -> Shelf {
        let library = Library(id: id ?? self.id, name: "书单", revision: UUID(), root: root ?? path,
                              documents: [], folders: [child])
        return Shelf(library: library, mode: mode)
    }

    private func key(_ shelf: Shelf, folder: UUID? = nil, mode: FolderViewMode = .cards) throws -> Memory.Key {
        try #require(Memory.Key(shelf: shelf, scope: .place(shelf.id, folder), mode: mode))
    }

    private func range(height: CGFloat = Sample.content) throws -> Memory.Range {
        try #require(Memory.Range(content: .init(width: Sample.width, height: height), visible: Sample.viewport))
    }

    private func enter(_ key: Memory.Key, expecting offset: CGFloat) throws -> Memory.Visit {
        let visit = memory.enter(key)
        visit.ready = true
        let bounds = try range()
        #expect(visit.restore(in: bounds) == offset)
        return visit
    }

    @Test("进入子目录再返回，父子位置分开，库版本更新后仍可按目录标识找回")
    func parentAndChild() throws {
        let bounds = try range()
        let parent = try key(shelf())
        let nested = try key(shelf(), folder: child.id)
        try enter(parent, expecting: .zero).record(Sample.parent, in: bounds)
        try enter(nested, expecting: .zero).record(Sample.child, in: bounds)
        _ = try enter(key(shelf()), expecting: Sample.parent)
        _ = try enter(nested, expecting: Sample.child)
    }

    @Test("同名异库、同标识异路径、权限和布局均隔离，新的工作区没有旧位置")
    func isolatedIdentities() throws {
        let bounds = try range()
        let book = shelf()
        let original = try key(book, folder: child.id)
        try enter(original, expecting: .zero).record(Sample.parent, in: bounds)
        let alternatives = try [
            key(shelf(id: UUID()), folder: child.id),
            key(shelf(root: path.appending(path: UUID().uuidString)), folder: child.id),
            key(shelf(.readOnly), folder: child.id),
            key(book, folder: child.id, mode: .list)
        ]
        for other in alternatives {
            try enter(other, expecting: .zero).record(Sample.child, in: bounds)
        }
        _ = try enter(original, expecting: Sample.parent)
        let fresh = Memory().enter(original)
        fresh.ready = true
        #expect(fresh.restore(in: bounds) == .zero)
    }

    @Test("无库范围、跨库或非文件路径不会创建可用的位置标识")
    func invalidIdentity() throws {
        let book = shelf()
        for scope in [Scope.all, .saved, .smart(UUID()), .folder(UUID(), child.id)] {
            #expect(Memory.Key(shelf: book, scope: scope, mode: .cards) == nil)
        }
        let invalid = try #require(URL(string: "paperisle:invalid"))
        #expect(Memory.Key(shelf: shelf(root: invalid), scope: .library(id), mode: .list) == nil)
    }

    @Test("滚动恢复的最小内容高度包含末行、卡片间距和列表行高")
    func minimumHeight() {
        typealias Layout = FolderPageLayout
        let pair = Layout.single + Layout.single
        let width = Layout.articleWidth * CGFloat(pair) + Layout.gap
        #expect(Layout.gridHeight(width: width, count: .zero, folders: true, mode: .cards) == .zero)
        #expect(Layout.gridHeight(width: width, count: pair, folders: true, mode: .cards) == Layout.tileHeight)
        #expect(Layout.gridHeight(width: width, count: pair + Layout.single, folders: false, mode: .cards)
                == Layout.articleHeight * CGFloat(pair) + Layout.gap)
        #expect(Layout.gridHeight(width: width, count: pair, folders: false, mode: .list)
                == Layout.listHeight * CGFloat(pair))
        #expect(Layout.gridHeight(width: .nan, count: .max, folders: true, mode: .list).isFinite)
    }

    @Test("数据未就绪、首帧仅有一屏或布局无效时不消费或覆盖存储位置")
    func delayedLayout() throws {
        let original = try key(shelf())
        let bounds = try range()
        try enter(original, expecting: .zero).record(Sample.parent, in: bounds)
        let visit = memory.enter(original)
        #expect(visit.restore(in: bounds) == nil)
        visit.record(.zero, in: bounds)
        visit.ready = true
        // The folder panel is already taller than the window while the
        // rows of the parent catalogue have yet to enter AppKit's frame.
        let panel = CGSize(width: Sample.width, height: Sample.page + Sample.child)
        let content = CGSize(width: Sample.width, height: Sample.content)
        #expect(Memory.Range(content: panel, visible: Sample.viewport, minimumHeight: Sample.content) == nil)
        #expect(Memory.Range(content: content, visible: Sample.viewport, minimumHeight: Sample.content) != nil)
        for invalid in [CGFloat.nan, .infinity, -.infinity, -Sample.width] {
            #expect(Memory.Range(content: content, visible: Sample.viewport, minimumHeight: invalid) == nil)
        }
        let placeholder = try range(height: Sample.page)
        #expect(visit.restore(in: placeholder) == nil)
        visit.record(.zero, in: placeholder)
        visit.record(.zero, in: bounds)
        #expect(visit.restore(in: bounds) == Sample.parent)
        for value in [CGFloat.zero, -Sample.width, .nan, .infinity] {
            let badWidth = CGSize(width: value, height: Sample.content)
            let badHeight = CGSize(width: Sample.width, height: value)
            for size in [badWidth, badHeight] {
                #expect(Memory.Range(content: size, visible: Sample.viewport) == nil)
                #expect(Memory.Range(content: Sample.viewport, visible: size) == nil)
            }
        }
    }

    @Test("切换文章或同页刷新只恢复一次，等待新内容时忽略空页位置")
    func restoreOnce() throws {
        let original = try key(shelf())
        let bounds = try range()
        let visit = try enter(original, expecting: .zero)
        visit.record(Sample.parent, in: bounds)
        #expect(visit.restore(in: bounds) == nil)
        visit.ready = false
        visit.record(.zero, in: bounds)
        visit.ready = true
        #expect(visit.restore(in: bounds) == nil)
        _ = try enter(original, expecting: Sample.parent)
    }

    @Test("同目录迅速重入后，旧页面延迟回调不能恢复或写入")
    func lateCallback() throws {
        let original = try key(shelf())
        let bounds = try range()
        let old = try enter(original, expecting: .zero)
        old.record(Sample.parent, in: bounds)
        let pending = memory.enter(original)
        pending.ready = true
        let current = try enter(original, expecting: Sample.parent)
        current.record(Sample.child, in: bounds)
        #expect(pending.restore(in: bounds) == nil)
        old.record(.zero, in: bounds)
        _ = try enter(original, expecting: Sample.child)
    }

    @Test("用户在恢复前已滚动时保留新位置，回到顶部后不再跳回")
    func userWins() throws {
        let original = try key(shelf())
        let bounds = try range()
        try enter(original, expecting: .zero).record(Sample.parent, in: bounds)
        let next = memory.enter(original)
        next.ready = true
        next.userDidScroll()
        next.record(Sample.child, in: bounds)
        #expect(next.restore(in: bounds) == nil)
        try enter(original, expecting: Sample.child).record(.zero, in: bounds)
        _ = try enter(original, expecting: .zero)
    }

    @Test("文档变短和越界滚动限制在可见范围，非有限坐标不写入")
    func clamp() throws {
        let original = try key(shelf())
        let bounds = try range()
        let visit = try enter(original, expecting: .zero)
        visit.record(.greatestFiniteMagnitude, in: bounds)
        visit.record(.nan, in: bounds)
        visit.record(-.infinity, in: bounds)
        _ = try enter(original, expecting: bounds.maximum)
        let shorter = try range(height: Sample.page + Sample.child)
        let next = memory.enter(original)
        next.ready = true
        #expect(next.restore(in: shorter) == Sample.child)
        next.record(-Sample.child, in: shorter)
        _ = try enter(original, expecting: .zero)
    }

    @Test("超出容量后淘汰最早记录，保留最后一次滚动的页面")
    func eviction() throws {
        let first = try key(shelf())
        let bounds = try range()
        try enter(first, expecting: .zero).record(Sample.parent, in: bounds)
        let others = try (.zero..<Memory.limit).map { _ in try key(shelf(id: UUID())) }
        for next in others { try enter(next, expecting: .zero).record(Sample.child, in: bounds) }
        _ = try enter(first, expecting: .zero)
        _ = try enter(#require(others.last), expecting: Sample.child)
    }
}
