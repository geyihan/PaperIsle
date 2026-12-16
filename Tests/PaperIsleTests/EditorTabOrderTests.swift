import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("笔记标签顺序")
struct EditorTabOrderTests {
    private enum Sample {
        static let title = "共读会"
        static let edit = "整理书单"
    }

    private func tab() -> EditorSession {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = Library(id: UUID(), name: Sample.title, revision: UUID(), root: root, documents: [])
        return EditorSession(library: library, document: Document(title: Sample.title, body: ""), files: [])
    }

    @Test("拖到另一端时依次顺移，同名标签保留原有会话、正文与选中状态")
    func reorder() {
        let a = tab(), b = tab(), c = tab()
        var state = EditorTabState()
        for item in [a, b, c] { state.open(item) }
        state.select(b.id)
        b.input.body = Sample.edit
        let moved = state.move(a.id, onto: c.id)
        #expect(moved)
        #expect(state.tabs.map(\.id) == [b.id, c.id, a.id])
        #expect(state.active === b && state.active?.input.body == Sample.edit)
        #expect(state.neighbor(TabPolicy.previous) == a.id)
        #expect(state.neighbor(TabPolicy.next) == c.id)
        state.move(b.id, onto: c.id)
        #expect(state.tabs.map(\.id) == [c.id, b.id, a.id])
        #expect(state.active === b)
        state.remove(b)
        #expect(state.active === a)
    }

    @Test("在知识库里向前移动标签保留目录，向左向右操作不循环或越界")
    func adjacent() {
        let a = tab(), b = tab(), c = tab()
        var state = EditorTabState()
        for item in [a, b, c] { state.open(item) }
        state.select(nil)
        state.move(c.id, onto: a.id)
        #expect(state.tabs.map(\.id) == [c.id, a.id, b.id] && state.selection == nil)
        #expect(state.adjacent(to: c.id, by: TabPolicy.previous) == nil)
        #expect(state.adjacent(to: b.id, by: TabPolicy.next) == nil)
        #expect(state.adjacent(to: a.id, by: TabPolicy.previous) == c.id)
        #expect(state.adjacent(to: a.id, by: TabPolicy.next) == b.id)
        for step in [Int.min, .zero, Int.max] { #expect(state.adjacent(to: a.id, by: step) == nil) }
    }

    @Test("空栏、原地放下或来源和目标已关闭时不改动顺序版本")
    func invalidTarget() {
        let a = tab(), b = tab()
        var state = EditorTabState()
        let empty = state.move(a.id, onto: b.id)
        #expect(!empty)
        state.open(a)
        let version = state.orderVersion
        for (source, target) in [(a.id, a.id), (a.id, b.id), (b.id, a.id)] {
            let moved = state.move(source, onto: target)
            #expect(!moved && state.orderVersion == version)
        }
        #expect(state.active === a && state.tabs.map(\.id) == [a.id])
    }

    @Test("拖放只接受当前标签栏的单个有效来源，拒绝已失效或多项请求")
    func dropValidation() {
        let a = tab(), b = tab()
        var state = EditorTabState()
        state.open(a)
        state.open(b)
        let version = state.orderVersion
        let source = EditorTabTransfer(source: a.id, version: version)
        #expect(state.dragSource([]) == nil)
        #expect(state.dragSource([source, source]) == nil)
        #expect(state.dragSource([.init(source: nil, version: version)]) == nil)
        #expect(state.dragSource([.init(source: UUID(), version: version)]) == nil)
        #expect(state.dragSource([.init(source: a.id, version: UUID())]) == nil)
        #expect(state.dragSource([source]) == a.id)
        state.move(a.id, onto: b.id)
        #expect(state.dragSource([source]) == nil)
    }

    @Test("切换活动标签不改变顺序版本，关闭再打开相同标识后拒绝旧的拖放")
    func staleDrag() {
        let a = tab(), b = tab()
        var state = EditorTabState()
        state.open(a)
        state.open(b)
        let source = EditorTabTransfer(source: b.id, version: state.orderVersion)
        state.select(a.id)
        #expect(state.dragSource([source]) == b.id)
        state.remove(b)
        let afterRemoval = state.orderVersion
        #expect(source.version != afterRemoval)
        state.open(b)
        #expect(state.orderVersion != afterRemoval)
        #expect(state.dragSource([source]) == nil)
    }
}
