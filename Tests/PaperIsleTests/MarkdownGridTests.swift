import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("Markdown 表格 · 文字编辑与阅读")
struct MarkdownGridTests {
    private enum Sample {
        static let before = "## 𠮷字与重音 e\u{301}\r\n\r\n"
        static let table = "| 书名 | 数量 |\r\n| :--- | ---: |\r\n| 春天 | 12 |"
        static let after = "\r\n\r\n下一段"
        static let note = before + table + after
        static let canvas = NSRect(x: .zero, y: .zero, width: 640, height: 355)
        static let cell = MarkdownCell(row: 1, column: 1)
        static let updated = "14"
        static let fence = "~~~"
    }
    private typealias S = Sample

    @MainActor private final class Editor {
        let session = MarkdownSession()
        let view = MarkdownTextView(frame: Sample.canvas)
        var body: String

        init(_ source: String = Sample.note) {
            body = source
            view.isRichText = false
            view.allowsUndo = true
            view.string = source
            view.delegate = session
            session.view = view
            end()
            update()
        }

        func update(live: Bool = true, active: Bool = true) {
            session.update(binding: Binding(get: { [unowned self] in body }, set: { [unowned self] in body = $0 }),
                           active: active, theme: .standard, live: live)
        }

        func end() { view.setSelectedRange(NSRange(location: view.string.utf16.count, length: .zero)) }

        func open(_ cell: MarkdownCell = Sample.cell) throws -> MarkdownTableRequest {
            let grid = try #require(view.typography.grids.last)
            session.openTable(at: MarkdownGrid.Hit(range: grid.range, cell: cell))
            return try #require(session.table)
        }
    }

    @Test("新建插入只写入一次，正文、撤销和重做一致")
    func insertAndUndo() throws {
        let editor = Editor("")
        editor.session.openTable()
        let request = try #require(editor.session.table)
        #expect(request.table == nil)
        var draft = MarkdownTableDraft()
        draft.rows[1][1] = "𠮷 | 春"
        #expect(editor.body.isEmpty)
        try editor.session.applyTable(draft, to: request)
        let output = editor.body
        #expect(editor.session.table == nil)
        #expect(try MarkdownTable.parse(output).first?.rows == draft.rows)
        #expect(editor.view.typography.grids.count == 1)
        editor.view.performHistory(redo: false)
        #expect(editor.body.isEmpty)
        #expect(editor.view.typography.grids.isEmpty)
        editor.view.performHistory(redo: true)
        #expect(editor.body.utf8.elementsEqual(output.utf8))
    }

    @Test("点击第二张相同表格只编辑对应位置，正文与前后换行逐字节保留")
    func duplicate() throws {
        let source = S.note + S.after + S.before + S.note
        let editor = Editor(source)
        let request = try editor.open()
        #expect(request.cell == S.cell)
        var draft = MarkdownTableDraft(table: request.table)
        draft.rows[S.cell.row][S.cell.column] = S.updated
        try editor.session.applyTable(draft, to: request)
        let parsed = try MarkdownTable.parse(editor.body)
        try #require(parsed.count == 2)
        #expect(parsed.first?.rows[1][1] == "12")
        #expect(parsed.last?.rows[1][1] == S.updated)
        #expect(editor.body.hasPrefix(S.note))
        #expect(editor.body.hasSuffix(S.after))
        editor.view.performHistory(redo: false)
        #expect(editor.body.utf8.elementsEqual(source.utf8))
    }

    @Test("光标进入表格与查找时显示原文，退出恢复，同一选区在源码能定位到单元格")
    func caret() throws {
        let editor = Editor()
        #expect(editor.view.typography.grids.count == 1)
        editor.session.startSearch()
        editor.session.query = "12"
        #expect(editor.session.count == 1)
        #expect(editor.view.typography.grids.isEmpty)
        editor.session.endSearch()
        #expect(editor.view.typography.grids.count == 1)
        let range = (editor.body as NSString).range(of: "12")
        editor.view.setSelectedRange(range)
        #expect(editor.view.typography.grids.isEmpty)
        editor.update(live: false)
        editor.session.openTable()
        let request = try #require(editor.session.table)
        #expect(request.cell == S.cell)
        try editor.session.applyTable(MarkdownTableDraft(table: request.table), to: request)
        #expect(editor.view.selectedRange() == range)
        #expect(editor.view.undoManager?.canUndo == false)
        editor.end()
        editor.update()
        #expect(editor.view.typography.grids.count == 1)
        #expect(editor.body.utf8.elementsEqual(S.note.utf8))
    }

    @Test("长表修改表头时保持视口，光标落在表格外以保留网格")
    func headerViewport() throws {
        let sample = try #require(MarkdownTable.parse(S.table).first)
        let extra = String(repeating: "\r\n| 资料 | 0 |", count: MarkdownTablePolicy.maxRows - sample.rows.count)
        let editor = Editor(S.before + S.table + extra + S.after)
        let view = editor.view
        let scroll = NSScrollView(frame: S.canvas)
        view.isVerticallyResizable = true
        view.textContainer?.widthTracksTextView = true
        view.maxSize = NSSize(width: S.canvas.width, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = view
        let manager = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        let grid = try #require(view.typography.grids.first)
        manager.ensureLayout(for: container)
        let glyph = manager.glyphIndexForCharacter(at: grid.range.location)
        let header = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: .zero, y: floor(header.minY + view.textContainerOrigin.y)))
        scroll.reflectScrolledClipView(clip)
        let origin = clip.bounds.origin
        try #require(origin.y > .zero)
        let last = manager.glyphIndexForCharacter(at: NSMaxRange(grid.range) - 1)
        let lastRow = manager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil)
        try #require(lastRow.minY > clip.bounds.maxY)
        let request = try editor.open(.first)
        var draft = MarkdownTableDraft(table: request.table)
        draft.rows[0][0] = "资料名称"
        try editor.session.applyTable(draft, to: request)
        manager.ensureLayout(for: container)
        #expect(clip.bounds.origin == origin)
        let updated = try #require(view.typography.grids.first)
        #expect(!updated.intersects(view.selectedRange()))
        #expect(updated.table.rows[0][0] == draft.rows[0][0])
    }

    @Test("表格内行级操作不制造撤销记录，源码手动编辑和撤销不受影响")
    func editableSource() throws {
        let editor = Editor()
        editor.update(live: false)
        let range = (S.note as NSString).range(of: "12")
        editor.view.setSelectedRange(range)
        for format in [MarkdownFormat.task, .list, .quote, .title] { editor.session.format(format) }
        #expect(editor.view.undoManager?.canUndo == false)
        #expect(editor.view.selectedRange() == range)
        editor.view.insertText(S.updated, replacementRange: range)
        #expect(editor.body == S.note.replacingOccurrences(of: "12", with: S.updated))
        editor.view.performHistory(redo: false)
        #expect(editor.body.utf8.elementsEqual(S.note.utf8))
    }

    @Test("过时稿件、切换到只读和选区移动时拒绝覆盖")
    func staleAndSelection() throws {
        let editor = Editor()
        let request = try editor.open()
        var draft = MarkdownTableDraft(table: request.table)
        draft.rows[1][1] = S.updated
        editor.view.setSelectedRange(.init(location: .zero, length: .zero))
        #expect(throws: Problem.self) { try editor.session.applyTable(draft, to: request) }
        editor.end()
        editor.update(active: false)
        #expect(throws: Problem.self) { try editor.session.applyTable(draft, to: request) }
        editor.update()
        editor.body = S.note + S.after
        editor.update()
        #expect(throws: Problem.self) { try editor.session.applyTable(draft, to: request) }
        #expect(editor.view.string.utf8.elementsEqual((S.note + S.after).utf8))
    }

    @Test("普通文字选区、无效命中和输入法组词均不会误开或误替换表格")
    func protected() throws {
        let editor = Editor()
        let range = (S.note as NSString).range(of: S.after)
        editor.view.setSelectedRange(range)
        editor.session.openTable()
        #expect(editor.session.table == nil)
        editor.session.openTable(at: .init(range: range, cell: S.cell))
        #expect(editor.session.table == nil)
        editor.end()
        editor.view.updatingMark = true
        editor.session.openTable()
        #expect(editor.session.table == nil)
        editor.view.updatingMark = false
        #expect(editor.body.utf8.elementsEqual(S.note.utf8))
    }

    @Test("网格与分隔行的实际高度、命中和 UTF-16 行对应")
    func geometry() throws {
        let editor = Editor()
        let view = editor.view
        let manager = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        let grid = try #require(view.typography.grids.first)
        manager.ensureLayout(for: container)
        for (index, line) in grid.table.lineRanges.enumerated() {
            let glyph = manager.glyphIndexForCharacter(at: line.location)
            let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let height = index == .zero ? GridMetrics.headingHeight : index == GridMetrics.delimiter ? GridMetrics.line : GridMetrics.rowHeight
            #expect(fragment.height == height)
            let point = NSPoint(x: view.textContainerOrigin.x + fragment.width * 0.75, y: view.textContainerOrigin.y + fragment.midY)
            let hit = MarkdownGrid.draw([grid], in: view, dirty: view.bounds, theme: .standard, hit: point)
            if index == GridMetrics.delimiter { #expect(hit == nil) }
            else { #expect(hit?.cell == MarkdownCell(row: index == .zero ? .zero : 1, column: 1)) }
        }
    }

    @Test("引用围栏退出和回车保护一致，预览与阅读页都使用实际显示文本的位置")
    func previewAndReader() throws {
        let fenced = S.fence + "\n" + S.table + "\n" + S.fence
        let mixed = S.note + "\n\n" + fenced
        let plan = try LiveMarkdown("> ~~~\n" + S.table + "\n> 后文")
        #expect(plan.lines.last?.block == .quote)
        let preview = MarkdownPreviewBlock.parse(mixed)
        #expect(preview.compactMap(\.table).count == 1)
        #expect(preview.last?.paragraph?.role == .code)
        let document = Document(title: "表格", body: mixed)
        let library = Library(id: UUID(), name: "模拟库", revision: UUID(), root: Desktop.myLibrary, documents: [document])
        let page = ReadingPage(entry: Entry(library: library, mode: .readOnly, doc: document), sourceID: nil)
        try #require(page.grids.count == 1)
        let table = try #require(page.grids.first)
        let display = (page.text as NSString).substring(with: table.range)
        #expect(display == S.table.replacingOccurrences(of: "\r\n", with: "\n"))
        #expect(ReadingMatches.find("春天", in: page.text).ranges.count == 2)
    }

    @Test("阅读页还原转义的竖线与反斜线后，后续表格仍按阅读文字定位")
    func decodedReading() throws {
        let escaped = S.table.replacingOccurrences(of: "春天", with: #"春\|天\\路"#)
        let source = escaped + S.after + S.before + S.table
        let text = source.replacingOccurrences(of: #"春\|天\\路"#, with: #"春|天\路"#)
        try #require(MarkdownTable.parse(source).count == 2)
        let display = AttributedString(text)
        let offset = S.before.utf16.count
        let grids = try #require(MarkdownGrid.reading(source, display: display, offset: offset))
        try #require(grids.count == 2)
        #expect(grids.first?.table.rows.last?.first == #"春|天\路"#)
        let block = try #require(Paragraph.parse(escaped).first)
        let live = try #require(MarkdownGrid.reading(block.text, display: block.styled, offset: offset))
        #expect(live.first?.table.rows.last == grids.first?.table.rows.last)
        let rendered = (S.before + text) as NSString
        #expect(rendered.substring(with: grids[1].range).utf8.elementsEqual(S.table.utf8))
        for grid in grids {
            let line = try #require(grid.table.lineRanges.last)
            let actual = NSRange(location: line.location + offset, length: line.length)
            #expect(rendered.substring(with: actual).hasSuffix("12 |"))
        }
    }

    @Test("网格隐藏主题字体溢出的标记，选中后恢复前景色，新增正文不会继承隐藏样式")
    func gridStyle() throws {
        let editor = Editor()
        let storage = try #require(editor.view.textStorage)
        let range = (editor.body as NSString).range(of: "春天")
        func color() -> NSColor? {
            storage.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
        }
        #expect(color() == NSColor.clear)
        editor.view.setSelectedRange(range)
        #expect(color() != NSColor.clear)
        editor.end()
        #expect(color() == NSColor.clear)
        #expect(editor.view.typingAttributes[.foregroundColor] as? NSColor != NSColor.clear)
        editor.update(live: false)
        #expect(color() != NSColor.clear)
    }
}
