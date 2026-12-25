import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("即时编辑 · 原生文字与排版")
struct MarkdownTypesetterTests {
    private enum Sample {
        static let heading = "## 章节"
        static let bold = "**要点**"
        static let link = "[说明](https://example.invalid/guide)"
        static let document = [heading, "正文 " + bold + " _斜体_ ~~旧~~ " + link, "> 引用", "- [ ] 事项", "末尾𠮷e\u{301}"]
            .joined(separator: "\r\n")
        static let canvas = NSRect(x: .zero, y: .zero, width: 480, height: 320)
        static let unicodeLine = "e\u{301}𠮷\r\n"
        static let fence = String(repeating: MarkdownFormat.code.rawValue, count: 3)
        static let opening = fence + "go"
        static let code = "package main"
        static let item = "3. 检查", next = "4. "
        static let lastLine = "\n# 末行"
        static let maxWait = Duration.seconds(5)
        static let retry = Duration.milliseconds(20)
    }

    @MainActor private final class Editor {
        let view = MarkdownTextView(frame: Sample.canvas)
        let session = MarkdownSession()
        var body: String

        init(_ source: String = Sample.document) {
            body = source
            view.isRichText = false
            view.allowsUndo = true
            view.string = source
            view.delegate = session
            view.didUnmark = { [weak session] in session?.commit() }
            session.view = view
            end()
            show()
        }

        func show(live: Bool = true, active: Bool = true, theme: DocumentTheme = .standard) {
            let binding = Binding(get: { [unowned self] in body }, set: { [unowned self] in body = $0 })
            session.update(binding: binding, active: active, theme: theme, live: live)
        }

        func end() { view.setSelectedRange(NSRange(location: view.string.utf16.count, length: .zero)) }

        func range(_ text: String) throws -> NSRange {
            let result = (view.string as NSString).range(of: text)
            try #require(result.location != NSNotFound)
            return result
        }

        func value(_ key: NSAttributedString.Key, _ text: String) throws -> Any? {
            let start = try range(text).location
            return view.textStorage?.attribute(key, at: start, effectiveRange: nil)
        }

        func size(_ text: String) throws -> CGFloat {
            let font = try value(.font, text) as? NSFont
            return try #require(font).pointSize
        }

        func masked(_ text: String) throws -> Bool {
            let start = try range(text).location
            let manager = try #require(view.layoutManager)
            let glyph = try #require((0..<manager.numberOfGlyphs).first { manager.characterIndexForGlyph(at: $0) == start })
            return manager.propertyForGlyph(at: glyph).contains(.null)
        }
    }

    @Test("高亮、数学符号和分隔线只改变显示，进入公式、查找和切换模式恢复源码")
    func inlineMath() throws {
        let sum = #"$\sum_{i=1}^n$"#
        let raw = "中文𠮷 ==重点== $x^2$ \r\n---\r\n\(sum)\r\n末尾"
        let edit = Editor(raw)
        #expect(try edit.value(.backgroundColor, "重点") != nil)
        #expect(try edit.masked("=="))
        #expect(try edit.masked("--\r\n"))
        let manager = try #require(edit.view.layoutManager)
        let previous = manager.glyphIndexForCharacter(at: try edit.range("重点").location)
        let rule = manager.glyphIndexForCharacter(at: try edit.range("---").location)
        #expect(manager.lineFragmentRect(forGlyphAt: rule, effectiveRange: nil).minY >
                manager.lineFragmentRect(forGlyphAt: previous, effectiveRange: nil).minY)
        // A parsed equation may still fall back to plain source if even one
        // subscript is missing from the selected font. Check TextKit's output.
        let start = try edit.range(sum).location
        let units = Array("∑ᵢ₌₁ⁿ".utf16)
        var expected = [CGGlyph](repeating: .zero, count: units.count)
        try #require(CTFontGetGlyphsForCharacters(FormulaGlyph.font, units, &expected, units.count))
        for (offset, value) in expected.enumerated() {
            let index = manager.glyphIndexForCharacter(at: start + offset)
            #expect(manager.glyph(at: index) == value)
            #expect(!manager.propertyForGlyph(at: index).contains(.null))
        }
        let dollar = try edit.range("$x^2$").location
        let glyph = manager.glyphIndexForCharacter(at: dollar)
        let rendered = manager.glyph(at: glyph)
        edit.view.setSelectedRange(NSRange(location: dollar + 2, length: .zero))
        #expect(manager.glyph(at: manager.glyphIndexForCharacter(at: dollar)) != rendered)
        edit.end()
        edit.session.startSearch()
        #expect(try !edit.masked("=="))
        #expect(try !edit.masked("--\r\n"))
        edit.session.endSearch()
        edit.show(live: false)
        #expect(try edit.value(.backgroundColor, "重点") == nil)
        #expect(edit.body.utf8.elementsEqual(raw.utf8))
        #expect(edit.view.undoManager?.canUndo == false)
    }

    @Test("选区高亮一次撤销，不改变前后换行、组合字符或未闭合公式")
    func highlightUndo() throws {
        let original = "标题\r\ne\u{301}𠮷\r\n$未闭合"
        let edit = Editor(original)
        edit.view.setSelectedRange(try edit.range("e\u{301}𠮷"))
        edit.session.format(.highlight)
        #expect(edit.body.contains("==e\u{301}𠮷=="))
        edit.view.performHistory(redo: false)
        #expect(edit.body.utf8.elementsEqual(original.utf8))
    }

    @Test("原文标记只在排版层折叠，链接无执行属性，强调和标题真实改变字形")
    func typography() throws {
        let edit = Editor()
        #expect(try edit.size("章节") > edit.size("正文"))
        let candidate = try edit.value(.font, "要点") as? NSFont
        let strong = try #require(candidate)
        #expect(NSFontManager.shared.traits(of: strong).contains(.boldFontMask))
        #expect(try edit.value(.obliqueness, "斜体") != nil)
        #expect(try edit.value(.strikethroughStyle, "旧") != nil)
        #expect(try edit.value(.underlineStyle, "说明") != nil)
        #expect(try edit.value(.link, "说明") == nil)
        for token in [Sample.heading, Sample.bold, Sample.link, "https:", "- [ ]"] {
            #expect(try edit.masked(token))
        }
        #expect(try !edit.masked("要点"))
        #expect(edit.view.string.utf8.elementsEqual(Sample.document.utf8))
        #expect(edit.view.undoManager?.canUndo == false)
    }

    @Test("插入点只展开正在修改的标记，查找可定位隐藏地址，结束后重新折叠")
    func cursorAndSearch() throws {
        let edit = Editor()
        let point = try edit.range("要点").location
        edit.view.setSelectedRange(NSRange(location: point, length: .zero))
        #expect(try !edit.masked(Sample.bold))
        #expect(try edit.masked(Sample.link))
        edit.end()
        #expect(try edit.masked(Sample.bold))
        edit.session.startSearch()
        edit.session.query = "example.invalid"
        #expect(edit.session.count == 1)
        #expect(try !edit.masked("https:"))
        edit.session.endSearch()
        #expect(try edit.masked("https:"))
        #expect(edit.view.string.utf8.elementsEqual(Sample.document.utf8))
    }

    @Test("源码、预览与所有文档主题保留选区、原文和撤销历史")
    func sourceAndTheme() throws {
        let edit = Editor()
        let selection = try edit.range("末尾𠮷")
        edit.view.setSelectedRange(selection)
        edit.session.format(.strike)
        let latest = edit.body
        let selected = edit.view.selectedRange()
        #expect(latest.contains("~~末尾𠮷~~"))
        for theme in DocumentTheme.allCases {
            edit.show(live: false, active: false, theme: theme)
            #expect(try !edit.masked(Sample.heading))
            #expect(try edit.size("章节") == edit.size("正文"))
            #expect(try edit.value(.strikethroughStyle, "末尾") == nil)
            edit.show(theme: theme)
            #expect(try edit.masked(Sample.heading))
            #expect(try edit.value(.strikethroughStyle, "末尾") != nil)
            #expect(edit.view.selectedRange() == selected)
            #expect(edit.view.string.utf8.elementsEqual(latest.utf8))
        }
        edit.view.performHistory(redo: false)
        #expect(edit.body.utf8.elementsEqual(Sample.document.utf8))
        edit.view.performHistory(redo: true)
        #expect(edit.body.utf8.elementsEqual(latest.utf8))
    }

    @Test("点击第二个同名任务仅修改对应方框，一个撤销操作恢复原文")
    func taskToggle() throws {
        let original = "- [x] 同名\r\n- [ ] 同名\r\n末尾"
        let edit = Editor(original)
        let selection = edit.view.selectedRange()
        let target = try edit.range("- [ ] ")
        edit.session.toggleTask(at: target)
        #expect(ChecklistParser.isSingleToggle(from: original, to: edit.body))
        #expect(edit.body == "- [x] 同名\r\n- [x] 同名\r\n末尾")
        #expect(edit.view.selectedRange() == selection)
        edit.view.performHistory(redo: false)
        #expect(edit.body == original)
        edit.show(live: false)
        edit.session.toggleTask(at: target)
        #expect(edit.body == original)
        edit.show()
        edit.session.toggleTask(at: .init(location: NSNotFound, length: .zero))
        #expect(edit.body == original)
    }

    @Test("空方框没有可勾选的任务，前缀保持可编辑")
    func emptyItem() throws {
        let edit = Editor("- [ ] \r\n- [x] 　 ")
        #expect(try !edit.masked("- [ ]"))
        #expect(try !edit.masked("- [x]"))
    }

    @Test("即时换行、退出和源码普通回车使用独立的撤销操作")
    func returnKey() throws {
        let source = "- [x] 完成"
        let edit = Editor(source)
        edit.view.insertNewline(nil)
        #expect(edit.body == source + "\n- [ ] ")
        edit.view.performHistory(redo: false)
        #expect(edit.body == source)
        edit.view.performHistory(redo: true)
        edit.end()
        edit.view.insertNewline(nil)
        #expect(edit.body == source + "\n")
        let plain = Editor(source)
        plain.show(live: false)
        plain.view.insertNewline(nil)
        #expect(plain.body == source + "\n")
    }

    @Test("代码块回车直接进入代码，写完跳到正文，源码不配对")
    func codeInput() throws {
        let edit = Editor(Sample.opening)
        edit.view.insertNewline(nil)
        let first = Sample.opening + "\n"
        let last = "\n" + Sample.fence + "\n"
        #expect(edit.body == first + last)
        #expect(edit.view.selectedRange() == NSRange(location: first.utf16.count, length: .zero))
        #expect(edit.view.typography.plan?.codeBlocks.first?.language == "go")
        #expect(try edit.value(.foregroundColor, Sample.opening) as? NSColor == .clear)
        edit.view.insertText(Sample.code, replacementRange: edit.view.selectedRange())
        #expect(edit.body == first + Sample.code + last)
        #expect(edit.session.exitCode())
        #expect(edit.view.selectedRange().location == edit.body.utf16.count)
        #expect(!edit.session.exitCode())
        edit.view.insertText(Sample.heading, replacementRange: edit.view.selectedRange())
        #expect(edit.body == first + Sample.code + last + Sample.heading)
        let undo = Editor(Sample.opening)
        undo.view.insertNewline(nil)
        undo.view.performHistory(redo: false)
        #expect(undo.body == Sample.opening)
        undo.view.performHistory(redo: true)
        #expect(undo.body == first + last)
        #expect(undo.view.selectedRange().location == first.utf16.count)
        undo.view.performHistory(redo: false)
        undo.view.performHistory(redo: true)
        undo.view.insertText(Sample.code, replacementRange: undo.view.selectedRange())
        #expect(undo.body == first + Sample.code + last)
        let plain = Editor(Sample.opening)
        plain.show(live: false)
        plain.view.insertNewline(nil)
        #expect(plain.body == first)
    }

    @Test("自动续号后一次退格，正文开头去编号和强制换行支持撤销")
    func listKeys() throws {
        let edit = Editor(Sample.item)
        edit.view.insertNewline(nil)
        let start = Sample.item + "\n"
        #expect(edit.body == start + Sample.next)
        edit.view.deleteBackward(nil)
        #expect(edit.body == start)
        #expect(edit.view.selectedRange() == NSRange(location: start.utf16.count, length: .zero))
        // Independent keystrokes normally arrive on separate event-loop turns.
        let single = Editor(start + Sample.next)
        single.view.deleteBackward(nil)
        single.view.performHistory(redo: false)
        #expect(single.body == start + Sample.next)
        #expect(single.view.selectedRange() == NSRange(location: single.body.utf16.count, length: .zero))
        single.view.performHistory(redo: true)
        #expect(single.body == start)
        let item = Editor(Sample.next + Sample.heading)
        item.view.setSelectedRange(.init(location: Sample.next.utf16.count, length: .zero))
        item.view.deleteBackward(nil)
        #expect(item.body == Sample.heading)
        #expect(item.view.selectedRange().location == .zero)
        let shift = Editor(Sample.item)
        #expect(shift.session.continueLine(.lineBreak))
        #expect(shift.body == start)
        shift.view.performHistory(redo: false)
        #expect(shift.body == Sample.item)
    }

    @Test("源码、选区和输入法组字时不拦截列表退格或代码块快捷键")
    func rawInput() throws {
        let edit = Editor(Sample.next)
        edit.show(live: false)
        #expect(!edit.session.continueLine(.backspace))
        #expect(!edit.session.continueLine(.lineBreak))
        edit.show()
        edit.view.setSelectedRange(try edit.range(Sample.next))
        #expect(!edit.session.continueLine(.backspace))
        edit.end()
        edit.view.updatingMark = true
        #expect(!edit.session.continueLine(.backspace))
        #expect(!edit.session.continueLine(.lineBreak))
        #expect(!edit.session.exitCode())
        #expect(edit.body == Sample.next)
    }

    @Test("输入法组合期间保留上次正文并延后样式切换")
    func composition() throws {
        let edit = Editor()
        edit.view.updatingMark = true
        edit.session.commit()
        edit.show(live: false, theme: .oneDark)
        #expect(edit.session.hasPendingInput)
        #expect(edit.view.theme == .standard)
        #expect(!edit.session.continueLine())
        edit.session.format(.title)
        #expect(edit.body.utf8.elementsEqual(Sample.document.utf8))
        edit.view.updatingMark = false
        edit.session.commit()
        #expect(!edit.session.hasPendingInput)
        #expect(edit.view.theme == .oneDark)
        #expect(try !edit.masked(Sample.bold))
    }

    @Test("原文等值替换后重建标题，外部追加与源码重绘不留下旧遮罩")
    func equalReplacement() throws {
        let edit = Editor()
        let full = NSRange(location: .zero, length: edit.body.utf16.count)
        edit.view.insertText(edit.body, replacementRange: full)
        #expect(try edit.masked(Sample.bold))
        #expect(try edit.size("章节") > edit.size("正文"))
        edit.body = "纯文字"
        edit.show()
        #expect(try !edit.masked("纯文字"))
        #expect(edit.view.string == edit.body)
    }

    @Test("长文本过期排版不会覆盖新稿或重新遮住源码")
    func delayedParse() async throws {
        let padding = String(repeating: "正文", count: LiveWritingMetrics.asyncThreshold)
        let edit = Editor(Sample.heading + "\n" + padding)
        edit.body = padding + "\n" + Sample.bold
        edit.show()
        let deadline = ContinuousClock.now + Sample.maxWait
        while try !edit.masked(Sample.bold) && ContinuousClock.now < deadline {
            try await Task.sleep(for: Sample.retry)
        }
        #expect(try edit.masked(Sample.bold))
        #expect(try !edit.masked("正文"))
        edit.body = Sample.heading + "\n" + padding
        edit.show()
        edit.show(live: false)
        try await Task.sleep(for: LiveWritingMetrics.settle + LiveWritingMetrics.settle)
        #expect(try !edit.masked(Sample.heading))
        #expect(edit.body == edit.view.string)
    }

    @Test("正文上限下组合重音、代理对与 CRLF 逐字节保留，能从即时排版查找末行并返回源码")
    func fullDocument() async throws {
        let budget = Policy.maxNote - Sample.lastLine.count
        let rows = String(repeating: Sample.unicodeLine, count: budget / Sample.unicodeLine.count)
        let source = rows + String(repeating: "文", count: budget - rows.count) + Sample.lastLine
        let edit = Editor(source)
        let deadline = ContinuousClock.now + Sample.maxWait
        while try edit.size("末行") <= WritingLayout.pointSize && ContinuousClock.now < deadline {
            try await Task.sleep(for: Sample.retry)
        }
        #expect(try edit.size("末行") > WritingLayout.pointSize)
        edit.view.setSelectedRange(NSRange(location: .zero, length: source.utf16.count))
        edit.session.startSearch()
        edit.session.query = "末行"
        #expect(edit.session.count == 1)
        edit.session.endSearch()
        edit.show(live: false)
        #expect(try edit.size("末行") == WritingLayout.pointSize)
        #expect(edit.view.string.utf8.elementsEqual(source.utf8))
        #expect(edit.body.utf8.elementsEqual(source.utf8))
    }
}
