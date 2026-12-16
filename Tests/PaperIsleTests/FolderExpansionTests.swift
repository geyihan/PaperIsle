import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("文件夹原地展开")
struct FolderExpansionTests {
    private enum Sample {
        static let book = "随笔集", group = "旅行", sibling = "阅读", child = "春季", leaf = "江南"
        static let direct = "Cafe\u{301}", normalized = "Café"
        static let firstRank = 0, secondRank = 1
        static let earlier = Date(timeIntervalSinceReferenceDate: .zero)
        static let later = earlier.addingTimeInterval(1)
    }

    private let shelf: Shelf
    private let index: LibraryIndex
    private let group, sibling, child, leaf: LibraryFolder
    private let intro, first, second, nested: Document
    private var root: Scope { .library(shelf.id) }
    private var section: Scope { .folder(shelf.id, group.id) }

    init() {
        let parent = LibraryFolder(name: Sample.group)
        let other = LibraryFolder(name: Sample.sibling)
        let middle = LibraryFolder(name: Sample.child, parentID: parent.id)
        let end = LibraryFolder(name: Sample.leaf, parentID: middle.id)
        group = parent
        sibling = other
        child = middle
        leaf = end
        intro = Document(title: "前言", body: Sample.book)
        first = Document(title: "A", body: Sample.direct, modified: Sample.earlier,
                         folderID: parent.id, position: Sample.secondRank)
        second = Document(title: "B", body: Sample.group, modified: Sample.later,
                          folderID: parent.id, position: Sample.firstRank)
        nested = Document(title: "C", body: Sample.leaf, folderID: end.id)
        let library = Library(id: UUID(), name: Sample.book, revision: UUID(),
                              root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                              documents: [nested, first, intro, second], folders: [end, parent, middle, other])
        shelf = Shelf(library: library, mode: .editor)
        index = LibraryIndex(library)
    }

    private func changed(id: UUID? = nil, path: URL? = nil, revision: UUID? = nil, mode: AccessMode? = nil,
                         documents: [Document]? = nil, folders: [LibraryFolder]? = nil) -> Shelf {
        let prior = shelf.library
        let library = Library(id: id ?? prior.id, name: prior.name, revision: revision ?? prior.revision,
                              root: path ?? prior.root, documents: documents ?? prior.documents,
                              folders: folders ?? prior.folders)
        return Shelf(library: library, mode: mode ?? shelf.mode)
    }

    private func expanded() -> FolderExpansionState {
        var state = FolderExpansionState()
        state.toggle(group.id, in: root, shelf: shelf, index: index)
        return state
    }

    private func preview(_ state: FolderExpansionState) throws -> FolderPreview {
        try #require(state.preview(in: root, shelf: shelf, index: index, order: .title))
    }

    private func entry(_ doc: Document, in source: Shelf? = nil) -> Entry {
        let book = source ?? shelf
        return Entry(library: book.library, mode: book.mode, doc: doc)
    }

    @Test("初始收起，同级改选只留一项，再点同一项收起")
    func toggleSiblings() throws {
        var state = FolderExpansionState()
        #expect(state.expanded(in: root, shelf: shelf, index: index) == nil)
        for target in [group, sibling] {
            let accepted = state.toggle(target.id, in: root, shelf: shelf, index: index)
            #expect(accepted)
            #expect(state.expanded(in: root, shelf: shelf, index: index) == target.id)
        }
        let empty = try preview(state)
        #expect(empty.articles(in: shelf, index: index).isEmpty)
        let closed = state.toggle(sibling.id, in: root, shelf: shelf, index: index)
        #expect(closed)
        #expect(state.preview(in: root, shelf: shelf, index: index, order: .title) == nil)
    }

    @Test("同库不同父层、异库同标识的文件夹独立记忆")
    func independentSelections() throws {
        var state = expanded()
        let initial = try preview(state)
        let other = changed(id: UUID())
        let otherRoot = Scope.library(other.id)
        let otherIndex = LibraryIndex(other.library)
        state.toggle(child.id, in: section, shelf: shelf, index: index)
        state.toggle(sibling.id, in: otherRoot, shelf: other, index: otherIndex)
        #expect(state.expanded(in: section, shelf: shelf, index: index) == child.id)
        #expect(state.expanded(in: otherRoot, shelf: other, index: otherIndex) == sibling.id)
        #expect(try preview(state) == initial)
    }

    @Test("缺失、越层、错误库和非目录范围的操作不覆盖有效选择")
    func rejectInvalidToggle() throws {
        var state = expanded()
        let initial = try preview(state)
        let invalid: [(UUID, Scope)] = [
            (UUID(), root), (child.id, root), (leaf.id, section), (group.id, section),
            (group.id, .library(UUID())), (child.id, .folder(shelf.id, UUID())),
            (group.id, .all), (group.id, .saved), (group.id, .smart(UUID()))
        ]
        for (id, scope) in invalid {
            let accepted = state.toggle(id, in: scope, shelf: shelf, index: index)
            #expect(!accepted)
        }
        #expect(try preview(state) == initial)
    }

    @Test("预览只取直属文章，标题、手动顺序和修改时间服从子目录排序")
    func directOrder() throws {
        let state = expanded()
        let byTitle = [first.id, second.id]
        let byRank = [second.id, first.id]
        let cases: [(LibraryOrder, [UUID])] = [
            (.title, byTitle), (.manual, byRank), (.latest, byRank), (.oldest, byTitle)
        ]
        for (order, expected) in cases {
            let result = try #require(state.preview(in: root, shelf: shelf, index: index, order: order))
            #expect(result.articles(in: shelf, index: index).map(\.doc.id) == expected)
        }
    }

    @Test("有孙文章、无直属文章的中间层预览为空，进入下一层才可见")
    func noRecursiveFallback() throws {
        var state = expanded()
        state.toggle(child.id, in: section, shelf: shelf, index: index)
        let middle = try #require(state.preview(in: section, shelf: shelf, index: index, order: .latest))
        #expect(middle.articles(in: shelf, index: index).isEmpty)
        let level = Scope.folder(shelf.id, child.id)
        state.toggle(leaf.id, in: level, shelf: shelf, index: index)
        let end = try #require(state.preview(in: level, shelf: shelf, index: index, order: .latest))
        #expect(end.articles(in: shelf, index: index).map(\.doc.id) == [nested.id])
    }

    @Test("当前文章校验拒绝上级、孙级、异库同标识和正文原始字节不同的条目")
    func validateArticleIdentity() throws {
        let state = expanded()
        let result = try preview(state)
        let valid = result.current(entry(first), in: shelf, index: index, scope: root, state: state)
        #expect(valid?.doc == first)
        var altered = first
        altered.body = Sample.normalized
        let invalid = [entry(intro), entry(nested), entry(first, in: changed(id: UUID())), entry(altered)]
        for candidate in invalid {
            #expect(result.current(candidate, in: shelf, index: index, scope: root, state: state) == nil)
        }
        #expect(result.current(entry(first), in: shelf, index: index, scope: section, state: state) == nil)
    }

    @Test("改选、收起和重新展开同一文件夹都不能复用旧点击回调")
    func invalidateDismissedPreview() throws {
        var state = expanded()
        let initial = try preview(state)
        for target in [sibling, sibling, group] {
            state.toggle(target.id, in: root, shelf: shelf, index: index)
            #expect(initial.current(entry(first), in: shelf, index: index, scope: root, state: state) == nil)
        }
        let reopened = try preview(state)
        #expect(reopened != initial)
        #expect(reopened.current(entry(first), in: shelf, index: index, scope: root, state: state)?.doc == first)
    }

    @Test("修订变更保留同级展开，旧预览和旧文章必须失效，重取后读取新顺序")
    func refreshAfterRevision() throws {
        var state = expanded()
        let old = try preview(state)
        let newer = changed(revision: UUID(), documents: [second, intro, nested, first])
        let latest = LibraryIndex(newer.library)
        state.prune(shelves: [newer], indexes: [newer.id: latest])
        #expect(state.expanded(in: root, shelf: newer, index: latest) == group.id)
        #expect(old.articles(in: newer, index: latest).isEmpty)
        #expect(old.current(entry(first, in: newer), in: newer, index: latest, scope: root, state: state) == nil)
        let fresh = try #require(state.preview(in: root, shelf: newer, index: latest, order: .manual))
        #expect(fresh.articles(in: newer, index: latest).map(\.doc.id) == [second.id, first.id])
        #expect(fresh.current(entry(first), in: newer, index: latest, scope: root, state: state) == nil)
        let current = fresh.current(entry(first, in: newer), in: newer, index: latest, scope: root, state: state)
        #expect(current?.library.revision == newer.library.revision)
    }

    @Test("根路径或权限改变后清退旧展开，重新挂载原库也不会恢复旧回调")
    func changedMount() throws {
        let original = expanded()
        let result = try preview(original)
        for replacement in [changed(path: shelf.library.root.appending(path: UUID().uuidString)), changed(mode: .readOnly)] {
            var state = original
            let live = LibraryIndex(replacement.library)
            #expect(state.preview(in: root, shelf: replacement, index: live, order: .title) == nil)
            #expect(result.articles(in: replacement, index: live).isEmpty)
            let candidate = entry(first, in: replacement)
            #expect(result.current(candidate, in: replacement, index: live, scope: root, state: state) == nil)
            state.prune(shelves: [replacement], indexes: [replacement.id: live])
            #expect(state.expanded(in: root, shelf: shelf, index: index) == nil)
        }
    }

    @Test("移动到其他上级或移除已展开目录后拒绝旧层级")
    func movedOrRemoved() throws {
        let state = expanded()
        let result = try preview(state)
        var moved = group
        moved.parentID = sibling.id
        let updates = [changed(folders: [moved, sibling, child, leaf]),
                       changed(documents: [intro], folders: [sibling])]
        for updated in updates {
            let revised = LibraryIndex(updated.library)
            #expect(state.expanded(in: root, shelf: updated, index: revised) == nil)
            #expect(result.articles(in: updated, index: revised).isEmpty)
            #expect(result.current(entry(first), in: updated, index: revised, scope: root, state: state) == nil)
        }
    }

    @Test("不匹配的目录索引和越界位置不读取不相关文档")
    func rejectInconsistentIndex() throws {
        var state = expanded()
        let before = try preview(state)
        let stale = LibraryIndex(changed(revision: UUID()).library)
        let accepted = state.toggle(sibling.id, in: root, shelf: shelf, index: stale)
        #expect(!accepted)
        #expect(state.expanded(in: root, shelf: shelf, index: stale) == nil)
        #expect(before.articles(in: shelf, index: stale).isEmpty)
        #expect(before.current(entry(first), in: shelf, index: stale, scope: root, state: state) == nil)
        #expect(before.articles(in: changed(documents: [intro]), index: index).isEmpty)
        #expect(before.articles(in: changed(documents: [nested, first, second, intro]), index: index).isEmpty)
        #expect(try preview(state) == before)
    }

    @Test("达到本机记忆上限时淘汰最早展开的父层")
    func boundedHistory() throws {
        var state = expanded()
        var others = [Shelf]()
        for _ in .zero..<FolderExpansionState.capacity {
            let other = changed(id: UUID())
            state.toggle(group.id, in: .library(other.id), shelf: other, index: LibraryIndex(other.library))
            others.append(other)
        }
        #expect(state.expanded(in: root, shelf: shelf, index: index) == nil)
        let retained = try #require(others.first)
        let live = LibraryIndex(retained.library)
        #expect(state.expanded(in: .library(retained.id), shelf: retained, index: live) == group.id)
    }
}
