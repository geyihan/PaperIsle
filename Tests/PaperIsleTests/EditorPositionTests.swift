import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("恢复标签的写作位置")
struct EditorPositionTests {
    private enum Sample {
        static let title = "未公开的标题"
        static let text = "e\u{301}𠮷\r\n夏日书会"
        static let query = "从不保留的搜索"
        static let range = (text as NSString).range(of: "夏日书会")
        static let start = NSRange(location: .zero, length: .zero)
        static let frame = NSRect(x: .zero, y: .zero, width: 470, height: 260)
        static let offset: CGFloat = 240
        static let long = String(repeating: text + "\n", count: LiveWritingMetrics.asyncThreshold / text.utf16.count + 1)
        static let wait = Duration.seconds(5)
        static let interval = Duration.milliseconds(20)
    }
    private typealias S = Sample

    @MainActor private final class Fixture {
        let markdown: MarkdownSession
        let scroll = MarkdownScrollView(frame: S.frame)
        let view = MarkdownTextView(frame: S.frame)
        let tab: EditorSession

        init(_ position: EditorPosition?, body: String = S.text, active: Bool = true) {
            let document = Document(title: S.title, body: body)
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            let library = Library(id: UUID(), name: S.title, revision: UUID(), root: root, documents: [document])
            tab = EditorSession(library: library, document: document, files: [])
            markdown = MarkdownSession(restoring: position)
            tab.markdown = markdown
            view.isRichText = false
            view.allowsUndo = true
            view.isVerticallyResizable = true
            view.maxSize = NSSize(width: S.frame.width, height: CGFloat.greatestFiniteMagnitude)
            view.textContainer?.widthTracksTextView = true
            view.string = body
            view.setSelectedRange(S.start)
            markdown.restorePosition(in: view, scroll: scroll)
            view.delegate = markdown
            scroll.documentView = view
            markdown.view = view
            markdown.update(binding: .constant(body), active: active, theme: .standard, live: markdown.mode == .live)
            scroll.layoutSubtreeIfNeeded()
        }
    }

    private func sample(_ mode: WritingMode = .live, range: NSRange = S.range, y: CGFloat = .zero) throws -> EditorPosition {
        try #require(EditorPosition(mode: mode, focused: mode == .source, showingOutline: true, wide: true,
                                    selection: range, scrollY: y))
    }

    @Test("各种显示方式和完整选区往返，配置不含正文、搜索词或标题")
    func roundTrip() throws {
        for mode in WritingMode.allCases {
            let original = try sample(mode)
            let editor = Fixture(original, active: false)
            editor.markdown.query = S.query
            let position = try #require(EditorPosition.capture(editor.tab))
            #expect(position == original)
            let bytes = try JSONEncoder().encode(position)
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(!text.contains(S.title) && !text.contains("夏日书会") && !text.contains(S.query))
            #expect(try JSONDecoder().decode(EditorPosition.self, from: bytes) == original)
            #expect(editor.view.undoManager?.canUndo == false)
            #expect(editor.tab.input.body.utf8.elementsEqual(S.text.utf8))
        }
    }

    @Test("越界、无穷大、非法视图和不可能的组合不能进入原生布局")
    func invalidInput() throws {
        let bytes = try JSONEncoder().encode(sample())
        let base = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let changes: [[String: Any]] = [
            ["location": -1], ["length": Int.max], ["scrollY": -1], ["mode": "不支持的模式"],
            ["mode": WritingMode.preview.rawValue, "focused": true],
            ["location": Policy.maxRecord, "length": 1]
        ]
        for change in changes {
            let data = try JSONSerialization.data(withJSONObject: base.merging(change) { _, new in new })
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(EditorPosition.self, from: data) }
        }
        for y in [CGFloat.nan, .infinity, .greatestFiniteMagnitude] {
            #expect(EditorPosition(mode: .source, focused: false, showingOutline: false, wide: false,
                                   selection: S.start, scrollY: y) == nil)
        }
    }

    @Test("组合字、代理对、CRLF 中间和超出正文的偏移均忽略")
    func boundaries() throws {
        for offset in [1, 3, 5, S.text.utf16.count + 1] {
            let bad = NSRange(location: offset, length: .zero)
            let editor = try Fixture(sample(range: bad, y: S.offset))
            #expect(editor.view.selectedRange() == S.start)
            #expect(editor.scroll.pending == nil)
        }
        let end = NSRange(location: S.text.utf16.count, length: .zero)
        let valid = try Fixture(sample(range: end))
        #expect(valid.view.selectedRange() == end)
    }

    @Test("组合输入中和编辑文本不同步时不采集偏移")
    func stale() {
        let editor = Fixture(nil)
        editor.view.updatingMark = true
        #expect(EditorPosition.capture(editor.tab) == nil)
        editor.view.updatingMark = false
        editor.tab.input.body = S.text.precomposedStringWithCanonicalMapping
        #expect(EditorPosition.capture(editor.tab) == nil)
    }

    @Test("后台长文等待即时排版，保留独立于选区的阅读位置")
    func asynchronousLayout() async throws {
        let position = try sample(y: S.offset)
        let editor = Fixture(position, body: S.long, active: false)
        #expect(EditorPosition.capture(editor.tab) == position)
        let deadline = ContinuousClock.now + S.wait
        while editor.scroll.pending != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: S.interval)
        }
        #expect(editor.scroll.pending == nil)
        #expect(editor.scroll.contentView.bounds.minY - editor.view.frame.minY == S.offset)
        #expect(editor.view.selectedRange() == S.range)
        #expect(editor.view.undoManager?.canUndo == false)
    }

    @Test("源码模式下容器和正文起点均为负，跨启动以正文顶部为滚动基准")
    func shiftedSourceFrame() async throws {
        func shift(_ editor: Fixture, by offset: CGFloat) throws {
            let manager = try #require(editor.view.layoutManager)
            let container = try #require(editor.view.textContainer)
            manager.ensureLayout(for: container)
            editor.view.setFrameOrigin(NSPoint(x: .zero, y: -offset))
            try #require(editor.view.frame.minY < -S.offset)
        }
        let first = try Fixture(sample(.source), body: S.long)
        try shift(first, by: S.offset + S.frame.height)
        let clip = first.scroll.contentView
        clip.scroll(to: NSPoint(x: .zero, y: first.view.frame.minY + S.offset))
        first.scroll.reflectScrolledClipView(clip)
        try #require(clip.bounds.minY < .zero)
        let saved = try #require(EditorPosition.capture(first.tab))
        try #require(saved.scrollY == S.offset)

        let next = Fixture(saved, body: S.long)
        try shift(next, by: S.frame.height)
        next.scroll.scheduleRestore()
        let deadline = ContinuousClock.now + S.wait
        while next.scroll.pending != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: S.interval)
        }
        #expect(next.scroll.pending == nil)
        #expect(next.scroll.contentView.bounds.minY - next.view.frame.minY == S.offset)
        #expect(next.view.selectedRange() == S.range)
        #expect(EditorPosition.capture(next.tab) == saved)
    }

    @Test("排版期间已移动选区时取消重定位")
    func newerSelection() throws {
        let editor = try Fixture(sample(y: S.offset), body: S.long)
        try #require(editor.scroll.pending != nil)
        editor.view.setSelectedRange(S.start)
        #expect(editor.scroll.pending == nil)
        #expect(editor.view.selectedRange() == S.start)
    }
}
