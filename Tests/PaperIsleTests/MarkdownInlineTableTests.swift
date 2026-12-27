import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("Markdown 表格 · 原位输入、右键和撤销")
struct MarkdownInlineTableTests {
    private enum Example {
        static let note = "段落\r\n\r\n| 项目 | 进度 |\r\n| --- | ---: |\r\n| 阅读 | 一半 |\r\n\r\n结尾"
        static let field = MarkdownCell(row: 1, column: 1)
        static let canvas = NSRect(x: .zero, y: .zero, width: 600, height: 340)
    }

    @MainActor private final class Page {
        let view = MarkdownTextView(frame: Example.canvas)
        let session = MarkdownSession()
        var text = Example.note
        var controller: MarkdownInlineTable { view.inlineTable }

        init() {
            view.allowsUndo = true
            view.isRichText = false
            view.string = text
            view.delegate = session
            session.view = view
            view.setSelectedRange(NSRange(location: text.utf16.count, length: .zero))
            update()
        }

        func update(visible: Bool = true) {
            session.update(binding: Binding(get: { [unowned self] in text }, set: { [unowned self] in text = $0 }),
                           active: visible, theme: .standard, live: true, visible: visible)
        }

        func hit(_ cell: MarkdownCell = Example.field) throws -> MarkdownGrid.Hit {
            let grid = try #require(view.typography.grids.first)
            return MarkdownGrid.Hit(range: grid.range, cell: cell)
        }

        func begin(_ cell: MarkdownCell = Example.field) throws -> NSTextField {
            controller.begin(try hit(cell), in: view)
            return try #require(view.subviews.compactMap { $0 as? NSTextField }.first)
        }
    }

    @Test("隐藏中的单格不能写入，恢复后仍能提交未完成输入")
    func hiddenCellCanResume() throws {
        let page = Page()
        let field = try page.begin()
        field.stringValue = "已完成"
        page.update(visible: false)
        #expect(!page.controller.finish() && page.controller.active)
        #expect(page.text == Example.note)
        page.update()
        #expect(page.controller.finish())
        #expect(page.text == Example.note.replacingOccurrences(of: "一半", with: field.stringValue))
        #expect(!page.session.hasPendingInput)
    }

    @Test("单格编辑不会打开表单，提交后一次撤销与重做")
    func replace() throws {
        let page = Page()
        let field = try page.begin()
        #expect(page.session.table == nil)
        #expect(page.session.hasPendingInput)
        #expect(field.stringValue == "一半")
        field.stringValue = "进度|已完成"
        #expect(page.text == Example.note)
        try #require(page.controller.finish())
        #expect(!page.session.hasPendingInput)
        #expect(field.superview == nil)
        let expected = Example.note.replacingOccurrences(of: "一半", with: "进度\\|已完成")
        #expect(page.text.utf8.elementsEqual(expected.utf8))
        page.view.performHistory(redo: false)
        #expect(page.text.utf8.elementsEqual(Example.note.utf8))
        page.view.performHistory(redo: true)
        #expect(page.text.utf8.elementsEqual(expected.utf8))
    }

    @Test("过长内容保留在输入框供修正，取消后不改变源码")
    func invalidInput() throws {
        let page = Page()
        let field = try page.begin()
        field.stringValue = String(repeating: "文", count: MarkdownTablePolicy.maxCell + 1)
        #expect(!page.controller.finish())
        #expect(page.session.issue != nil)
        #expect(page.controller.active)
        #expect(page.controller.control(field, textView: page.view, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(!page.controller.active)
        #expect(page.text == Example.note)
        #expect(page.view.undoManager?.canUndo == false)
    }

    @Test("未提交的输入或旧右键菜单不会覆盖后续外部修订")
    func stale() throws {
        let page = Page()
        let menu = try #require(page.controller.menu(at: page.hit(), in: page.view))
        let item = try #require(menu.item(withTitle: "删除当前行"))
        let field = try page.begin()
        field.stringValue = "未提交"
        let external = Example.note.replacingOccurrences(of: "一半", with: "新的进度")
        page.text = external
        page.update()
        #expect(!page.controller.finish())
        #expect(field.stringValue == "未提交")
        #expect(page.controller.control(field, textView: page.view, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        page.controller.performItem(item)
        #expect(page.text == external)
    }

    @Test("表头删除被禁用，右键插列跳过表单且可撤销")
    func contextActions() throws {
        let page = Page()
        let hit = try page.hit(.first)
        let menu = try #require(page.controller.menu(at: hit, in: page.view))
        #expect(menu.item(withTitle: "删除当前行")?.isEnabled == false)
        page.controller.performItem(try #require(menu.item(withTitle: "在右侧插入列")))
        #expect(page.session.table == nil)
        #expect(try MarkdownTable.parse(page.text).first?.rows[1] == ["阅读", "", "一半"])
        page.view.performHistory(redo: false)
        #expect(page.text == Example.note)
    }

    @Test("组词时不激活格子，Tab 可提交并移动到同一行的下一格")
    func compositionAndTab() throws {
        let page = Page()
        let hit = try page.hit()
        page.view.updatingMark = true
        page.controller.begin(hit, in: page.view)
        #expect(page.controller.active == false)
        page.view.updatingMark = false
        let field = try page.begin(MarkdownCell(row: 1, column: 0))
        field.stringValue = "学习"
        #expect(page.controller.control(field, textView: page.view, doCommandBy: #selector(NSResponder.insertTab(_:))))
        let next = try #require(page.view.subviews.compactMap { $0 as? NSTextField }.first)
        #expect(next.stringValue == "一半")
        #expect(page.text.contains("学习"))
    }

    @Test("末格 Tab 同步写入并追加空行，撤销恢复原表")
    func appendLast() throws {
        let page = Page()
        let field = try page.begin()
        field.stringValue = "已完成"
        #expect(page.controller.control(field, textView: page.view, doCommandBy: #selector(NSResponder.insertTab(_:))))
        let table = try #require(try MarkdownTable.parse(page.text).first)
        #expect(table.rows.count == 3 && table.rows[1][1] == "已完成")
        #expect(table.rows.last == ["", ""])
        #expect(page.controller.active)
        #expect(page.controller.finish())
        page.view.performHistory(redo: false)
        #expect(page.text == Example.note)
    }

    @Test("上下键按列定位，行列选区排除对齐线和转义竖线")
    func verticalSelection() throws {
        let page = Page()
        let field = try page.begin()
        field.stringValue = "进度|一半"
        #expect(page.controller.control(field, textView: page.view, doCommandBy: #selector(NSResponder.moveUp(_:))))
        let next = try #require(page.view.subviews.compactMap { $0 as? NSTextField }.first)
        #expect(next.stringValue == "进度")
        #expect(page.controller.finish())
        let table = try #require(try MarkdownTable.parse(page.text).first)
        let source = page.text as NSString
        let column = table.selection(at: Example.field, column: true, in: page.text)
        #expect(column.map { source.substring(with: $0) } == ["进度", "进度\\|一半"])
        let row = table.selection(at: Example.field, column: false, in: page.text)
        #expect(row.map { source.substring(with: $0) } == ["| 阅读 | 进度\\|一半 |"])
        let menu = try #require(page.controller.menu(at: page.hit(), in: page.view))
        page.controller.performItem(try #require(menu.item(withTitle: "选中此列")))
        #expect(page.view.selectedRanges.map(\.rangeValue) == column)
    }

    @Test("输出长表时保留末行，不扩大正文编辑限制")
    func longTable() throws {
        let rows = (1...MarkdownTablePolicy.maxRows).map { "| 行 \($0) |" }
        let text = (["| 标题 |", "| --- |"] + rows).joined(separator: "\n")
        #expect(try MarkdownTable.parse(text).isEmpty)
        let blocks = MarkdownPreviewBlock.parse(text, forOutput: true)
        let table = try #require(blocks.first?.table)
        #expect(table.rows.count == MarkdownTablePolicy.maxRows + 1)
        #expect(table.rows.last?.first == "行 \(MarkdownTablePolicy.maxRows)")
    }

    @Test("AppKit 隐藏窗口的真实字段编辑器保留组词，离焦提交一次")
    func fieldEditor() throws {
        // No window is ordered on screen. A detached text field alone cannot
        // catch focus churn when AppKit lends it the window's field editor.
        _ = NSApplication.shared
        let window = NSWindow(contentRect: Example.canvas, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let page = Page()
        window.contentView = page.view
        try #require(window.makeFirstResponder(page.view))
        let field = try page.begin()
        let editor = try #require(field.currentEditor() as? NSTextView)
        let marked = "pinyin"
        editor.setMarkedText(marked, selectedRange: NSRange(location: marked.utf16.count, length: .zero),
                             replacementRange: NSRange(location: .zero, length: editor.string.utf16.count))
        #expect(!page.controller.finish())
        #expect(page.text == Example.note)
        editor.unmarkText()
        editor.string = "拼音"
        editor.didChangeText()
        try #require(window.makeFirstResponder(page.view))
        #expect(!page.controller.active)
        #expect(field.superview == nil)
        #expect(page.text == Example.note.replacingOccurrences(of: "一半", with: "拼音"))
        page.view.performHistory(redo: false)
        #expect(page.text.utf8.elementsEqual(Example.note.utf8))
    }
}
