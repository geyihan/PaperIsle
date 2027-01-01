import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
struct EditorThemeTests {
    @Test("正文切换文档主题保留选区、撤销栈和当前查找位置，恢复系统主题时清除固定配色")
    func editorRoundTrip() throws {
        let text = "𠮷字 核对 𠮷字"
        let selection = (text as NSString).range(of: "𠮷字")
        let current = (text as NSString).range(of: "𠮷字", options: .backwards)
        let session = MarkdownSession()
        let scroll = NSScrollView()
        let view = MarkdownTextView(frame: .zero)
        view.isRichText = false
        view.string = text
        view.setSelectedRange(selection)
        view.delegate = session
        scroll.documentView = view
        session.view = view
        let history = try #require(view.undoManager)
        history.registerUndo(withTarget: view) { _ in }
        let manager = try #require(view.layoutManager)
        let cursor = view.insertionPointColor
        func highlight(_ key: NSAttributedString.Key) -> NSColor? {
            manager.temporaryAttribute(key, atCharacterIndex: current.location, effectiveRange: nil) as? NSColor
        }
        session.update(binding: .constant(text), active: true, theme: .standard)
        session.startSearch()
        session.step(forward: true)
        for theme in DocumentTheme.allCases {
            guard let palette = theme.palette else { continue }
            session.update(binding: .constant(text), active: true, theme: theme)
            #expect(view.string.utf8.elementsEqual(text.utf8))
            #expect(view.selectedRange() == selection)
            #expect(history.canUndo)
            #expect(scroll.drawsBackground && scroll.backgroundColor == palette.canvas)
            #expect(view.textColor == palette.body && view.insertionPointColor == palette.body)
            #expect(view.selectedTextAttributes[.backgroundColor] as? NSColor == palette.selection)
            #expect(highlight(.backgroundColor) == palette.selection)
            #expect(highlight(.foregroundColor) == palette.selectionText)
        }
        session.update(binding: .constant(text), active: true, theme: .standard)
        #expect(!scroll.drawsBackground && scroll.appearance == nil)
        #expect(view.textColor == .labelColor && view.insertionPointColor == cursor)
        #expect(highlight(.foregroundColor) == nil && highlight(.backgroundColor) != nil)
        session.endSearch()
        #expect(highlight(.backgroundColor) == nil)
    }

    @Test("输入法标记期间延后换色，提交后仅应用最后一次选择")
    func composition() {
        let text = "拼音输入"
        let session = MarkdownSession()
        let view = MarkdownTextView(frame: .zero)
        view.string = text
        session.view = view
        view.updatingMark = true
        session.update(binding: .constant(text), active: true, theme: .oneLight)
        session.update(binding: .constant(text), active: true, theme: .mdmdtDark)
        #expect(view.theme == .standard)
        view.updatingMark = false
        session.commit()
        #expect(view.theme == .mdmdtDark)
        #expect(view.string == text)
    }

    @Test("预览为强调和行内代码上色，保留原始链接、代码与标题语义")
    func preview() throws {
        let body = Paragraph(id: 0, text: "**重点** 与 `code`", role: .body)
        let literals = [
            Paragraph(id: 0, text: "[链接](https://example.invalid)", role: .body),
            Paragraph(id: 0, text: "<script>测试</script>", role: .body),
            Paragraph(id: 0, text: "**原样**", role: .code),
            Paragraph(id: 0, text: "**标题**", role: .heading, level: 2)
        ]
        for theme in DocumentTheme.allCases {
            guard let palette = theme.palette else { continue }
            let styled = ThemedWritingBlock.inline(body, palette: palette)
            #expect(String(styled.characters) == String(body.styled.characters))
            let emphasis = try #require(styled.range(of: "重点"))
            let code = try #require(styled.range(of: "code"))
            #expect(styled[emphasis].swiftUI.foregroundColor == Color(nsColor: palette.emphasis))
            #expect(styled[code].swiftUI.foregroundColor == Color(nsColor: palette.inlineCode))
            #expect(styled[code].swiftUI.backgroundColor == Color(nsColor: palette.inlineBackground))
            for block in literals {
                let result = ThemedWritingBlock.inline(block, palette: palette)
                #expect(result == block.styled)
                #expect(result.runs.allSatisfy { $0.foundation.link == nil })
            }
        }
    }
}
