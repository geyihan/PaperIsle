import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("阅读和 Markdown 写作选区")
struct WritingTextSelectionTests {
    @MainActor
    private final class Editor {
        let session = MarkdownSession()
        let view = MarkdownTextView(frame: .zero)
        var body: String

        init(_ text: String) {
            body = text
            view.isRichText = false
            view.allowsUndo = true
            view.string = text
            view.delegate = session
            session.view = view
            update()
        }

        func update(active: Bool = true) {
            session.update(binding: Binding(get: { [unowned self] in body }, set: { [unowned self] in body = $0 }),
                           active: active, theme: .standard)
        }

        func select(_ text: String) throws -> WritingTextSelection {
            let range = (view.string as NSString).range(of: text)
            try #require(range.location != NSNotFound)
            view.setSelectedRange(range)
            return try #require(session.writingSelection())
        }
    }

    @Test("空选区、多选区、非法 UTF-16 偏移和半个组合字符均不回退到全文")
    func boundaries() throws {
        let body = "𠮷字 e\u{301}\r\n结尾"
        let editor = Editor(body)
        editor.view.setSelectedRange(.init(location: .zero, length: .zero))
        #expect(editor.session.writingSelection() == nil)
        #expect(editor.session.issue == AppleWritingUI.selectionHint)
        let ranges = ["字", "结尾"].map { NSValue(range: (body as NSString).range(of: $0)) }
        editor.view.selectedRanges = ranges
        #expect(editor.session.writingSelection() == nil)
        let revision = UUID()
        for range in [NSRange(location: NSNotFound, length: 1), NSRange(location: 1, length: Int.max),
                      NSRange(location: -1, length: 1), NSRange(location: 1, length: -1)] {
            #expect(WritingTextSelection(in: body, range: range, revision: revision) == nil)
        }
        for cluster in ["𠮷", "e\u{301}", "\r\n", "👩‍💻"] {
            let part = NSRange(location: .zero, length: 1)
            #expect(WritingTextSelection(in: cluster, range: part, revision: revision) == nil)
            let whole = NSRange(location: .zero, length: cluster.utf16.count)
            #expect(WritingTextSelection(in: cluster, range: whole, revision: revision)?.text == cluster)
        }
    }

    @Test("仅替换 Markdown 选区，正文绑定、选区和撤销重做同步")
    func confirmedEdit() throws {
        let body = "# 示例𠮷\n**旧段落**\n旧段落"
        let editor = Editor(body)
        let original = try editor.select("旧段落")
        #expect(original.text == "旧段落")
        #expect(editor.session.isCurrent(original))
        #expect(editor.body == body && editor.view.string == body)
        let replacement = "新𠮷字 e\u{301}"
        let expected = "# 示例𠮷\n**新𠮷字 e\u{301}**\n旧段落"
        try editor.session.applyWritingResult(replacement, to: original)
        #expect(editor.body == expected && editor.view.string == expected)
        #expect(editor.view.selectedRange() == (expected as NSString).range(of: replacement))
        #expect(!editor.session.isCurrent(original))
        editor.view.performHistory(redo: false)
        #expect(editor.body == body && editor.view.string == body)
        #expect(!editor.session.isCurrent(original))
        editor.view.performHistory(redo: true)
        #expect(editor.body == expected && editor.view.string == expected)
    }

    @Test("选区切换、绑定变化、只读、输入法和扩展停用阻止旧回调")
    func stale() throws {
        let body = "é前缀，选择，选择"
        let editor = Editor(body)
        let selection = try editor.select("选择")
        func reject(_ stale: WritingTextSelection) {
            #expect(!editor.session.isCurrent(stale))
            #expect(throws: Problem.self) { try editor.session.applyWritingResult("忽略", to: stale) }
            #expect(editor.view.string == body)
        }
        editor.view.setSelectedRange((body as NSString).range(of: "选择", options: .backwards))
        reject(selection)
        editor.view.setSelectedRange(selection.range)
        editor.body = "e\u{301}前缀，选择，选择"
        reject(selection)
        editor.body = body
        editor.view.updatingMark = true
        reject(selection)
        #expect(editor.session.writingSelection() == nil)
        editor.view.updatingMark = false
        editor.update(active: false)
        reject(selection)
        #expect(editor.session.writingSelection() == nil)
        editor.update()
        reject(selection)
        let pending = try editor.select("选择")
        editor.session.cancelWriting()
        reject(pending)
        #expect(editor.body == body)
    }

    @Test("拒绝空白、超限、非法字符、会合并相邻字符的结果及正文整体溢出")
    func invalidResults() throws {
        let editor = Editor("前段落后")
        let selection = try editor.select("段落")
        let excessive = String(repeating: "字", count: AppleWritingPolicy.maxInput + 1)
        for value in ["", " \n", "\u{0}", excessive, "\u{301}合并"] {
            #expect(throws: Problem.self) { try editor.session.applyWritingResult(value, to: selection) }
        }
        #expect(editor.body == "前段落后")
        let long = Editor(excessive)
        let tooMuch = try long.select(excessive)
        #expect(throws: Problem.self) { try long.session.applyWritingResult("短", to: tooMuch) }
        let full = Editor("始" + String(repeating: "字", count: Policy.maxNote - 1))
        let first = try full.select("始")
        #expect(throws: Problem.self) { try full.session.applyWritingResult("开头", to: first) }
        #expect(full.body == full.view.string && full.body.count == Policy.maxNote)
    }

    @Test("阅读仅取当前渲染页的可见单选区，禁用扩展保留系统菜单并撤销旧回调")
    func readOnly() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let phrase = "核对𠮷字"
        let document = Document(title: "测试文档", body: "首段 **\(phrase)**，然后确认。")
        let library = Library(id: UUID(), name: "测试库", revision: UUID(), root: root, documents: [document])
        let session = ReadingSession(entry: Entry(library: library, mode: .readOnly, doc: document),
                                     history: ReadingHistory(file: root.appending(path: ReadingPolicy.historyName)))
        let format = ReadingFormat(size: .regular, serif: false, focus: false, dark: false)
        let scroll = PageScrollView(frame: .init(origin: .zero, size: Desktop.minSize))
        let view = ReadingBodyView(frame: scroll.bounds)
        view.isEditable = false
        view.isSelectable = true
        scroll.documentView = view
        let coordinator = ReadingText.Coordinator()
        coordinator.attach(scroll, view)
        defer { ReadingText.dismantleNSView(scroll, coordinator: coordinator) }
        var captured: [String] = []
        coordinator.update(session: session, format: format, action: { _ in }, capture: { _ in },
                           writing: { page, range in
            if let selection = coordinator.writingSelection(page: page, range: range) {
                captured.append(selection.text)
            }
        })
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
             timestamp: .zero, windowNumber: .zero, context: nil, eventNumber: .zero, clickCount: 1, pressure: .zero))
        func menu() throws -> NSMenu {
            let original = NSMenu()
            original.addItem(withTitle: "复制", action: nil, keyEquivalent: "")
            return try #require(coordinator.textView(view, menu: original, for: event, at: view.selectedRange().location))
        }
        let range = (view.string as NSString).range(of: phrase)
        try #require(range.location != NSNotFound)
        view.setSelectedRange(range)
        let item = try #require(try menu().item(withTitle: AppleWritingUI.title))
        let selector = try #require(item.action)
        _ = coordinator.perform(selector, with: item)
        #expect(captured == [phrase])
        #expect(coordinator.writingSelection(page: UUID(), range: range) == nil)
        view.isHidden = true
        #expect(coordinator.writingSelection(page: session.page.id, range: range) == nil)
        view.isHidden = false
        view.setSelectedRange((view.string as NSString).range(of: "确认"))
        _ = coordinator.perform(selector, with: item)
        view.setSelectedRange(range)
        coordinator.update(session: session, format: format, action: { _ in }, capture: { _ in })
        _ = coordinator.perform(selector, with: item)
        #expect(captured == [phrase])
        #expect(try menu().item(withTitle: AppleWritingUI.title) == nil)
        #expect(try menu().item(withTitle: "复制") != nil)
        #expect(!view.isEditable && view.string == session.page.text)
    }
}
