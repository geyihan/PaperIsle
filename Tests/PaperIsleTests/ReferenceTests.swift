import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("双文档对照")
struct ReferenceTests {
    private enum Sample {
        static let title = "五月", text = "林间的风", revision = "湖边的风", library = "书摘", folder = "旅行"
        static let smallWidth: CGFloat = 878, largeWidth: CGFloat = 1400
    }
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let doc = Document(title: Sample.title, body: Sample.text)
    private let id = UUID()

    private func shelf(_ mode: AccessMode = .editor, at path: URL? = nil, empty: Bool = false) -> Shelf {
        let library = Library(id: id, name: Sample.library, revision: UUID(), root: path ?? root,
                              documents: empty ? [] : [doc])
        return Shelf(library: library, mode: mode)
    }

    @Test("右侧按标识取实时版本，换库、同库异路径、卸载、改权限或删除不会显示旧文")
    func mount() {
        let target = ReferenceTarget(key: EntryKey(library: id, document: doc.id), root: root, mode: .editor, tabID: nil)
        #expect(target.resolve(shelves: [shelf()], tabs: [])?.doc == doc)
        for rows in [[], [shelf(.readOnly)], [shelf(at: root.appending(path: Sample.folder))],
                     [shelf(empty: true)], [shelf(), shelf()]] {
            #expect(target.resolve(shelves: rows, tabs: []) == nil)
        }
    }

    @Test("引用已打开的笔记显示待保存的输入，保留正式文档和会话身份")
    func unsaved() throws {
        let source = shelf()
        let tab = EditorSession(library: source.library, document: doc, files: [])
        tab.input.body = Sample.revision
        let target = try #require(ReferenceTarget.make(tab: tab, shelves: [source]))
        #expect(target.resolve(shelves: [source], tabs: [tab])?.doc.body == Sample.revision)
        #expect(source.library.documents.first?.body == Sample.text)
        let other = EditorSession(library: source.library, document: doc, files: [])
        #expect(target.resolve(shelves: [source], tabs: [other]) == nil)
        #expect(target.resolve(shelves: [shelf(empty: true)], tabs: [tab]) == nil)
        #expect(target.resolve(shelves: [source], tabs: []) == nil)
        #expect(tab.needsDecision)
    }

    @Test("只读标签保持只读，挂载修订变更后不复用旧内容")
    func reader() throws {
        let source = shelf(.readOnly)
        let entry = Entry(library: source.library, mode: source.mode, doc: doc)
        let tab = try #require(EditorSession(reading: entry, in: [source]))
        let target = try #require(ReferenceTarget.make(tab: tab, shelves: [source]))
        #expect(target.resolve(shelves: [source], tabs: [tab])?.mode == .readOnly)
        #expect(target.resolve(shelves: [shelf(.readOnly)], tabs: [tab]) == nil)
        #expect(ReferenceTarget.make(tab: tab, shelves: [shelf()]) == nil)
    }

    @Test("临时参考栏偏移只留在独立内存，不改动主阅读进度")
    func transient() throws {
        let source = shelf(.readOnly)
        let entry = Entry(library: source.library, mode: source.mode, doc: doc)
        let main = ReadingHistory(file: root)
        let side = ReadingHistory(file: root, transient: true)
        let anchor = ReadingMark(key: entry.id, modified: doc.modified, source: nil, offset: doc.body.utf16.count)
        side.remember(anchor)
        side.flush()
        #expect(side.lookup(entry)?.offset == anchor.offset)
        #expect(main.lookup(entry) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test("窗口缩小或拖动越界不遮住左侧，非法尺寸不会导致无效布局")
    func widths() {
        typealias Rule = ReferencePolicy
        for width in [Sample.smallWidth, Sample.largeWidth] {
            for drag: CGFloat? in [nil, .nan, .infinity, -width, width, width * Rule.initialFraction] {
                let panel = Rule.width(total: width, preferred: drag)
                #expect(panel.isFinite && panel >= Rule.rightMinimum)
                #expect(width - panel - Rule.divider >= Rule.leftMinimum)
            }
        }
        for width in [CGFloat.zero, .nan, .infinity, -Sample.largeWidth] {
            #expect(Rule.width(total: width, preferred: nil) == .zero)
        }
    }
}
