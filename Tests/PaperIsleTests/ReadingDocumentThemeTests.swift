import AppKit
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
@Suite("原生文档主题与阅读定位")
struct ReadingDocumentThemeTests {
    private func page() -> ReadingPage {
        let target = Document(title: "笔记", body: "示例")
        let body = """
        # 一级标题
        ## 二级 [[笔记]]
        ### 三级标题

        𠀀 **重点** 和 `示例`，参见 [[笔记]]。

        > 引用
        > 续行

        ```
        first
        second
        ```
        """
        let doc = Document(title: "阅读测试", body: body, references: [target.title: target.id])
        let library = Library(id: UUID(), name: "示例", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [doc, target])
        return ReadingPage(entry: Entry(library: library, mode: .readOnly, doc: doc), sourceID: nil)
    }

    @Test("同一文档内不同级别独立排版，标题、链接、引用、代码块保留 UTF-16 位置")
    func typography() throws {
        let page = page()
        let headings = page.runs.filter { $0.style == .heading }
        #expect(headings.compactMap(\.depth) == [1, 2, 3])
        try #require(page.documentLinks.count == 2)
        let original = ReadingFormat(size: .regular, serif: false, focus: true, dark: false, style: .plain, hasActions: true)
        let standard = original.render(page)
        for theme in DocumentTheme.allCases {
            guard let palette = theme.palette else { continue }
            var format = original
            format.theme = theme
            #expect(!format.sharesTypesetting(with: original))
            let styled = format.render(page)
            format = ReadingFormat(size: .regular, serif: false, focus: true, dark: true, style: .plain, hasActions: true, theme: theme)
            #expect(format.render(page).isEqual(to: styled))
            #expect(styled.string == standard.string)
            for heading in headings {
                let depth = try #require(heading.depth)
                let font = try #require(styled.attribute(.font, at: heading.range.location, effectiveRange: nil) as? NSFont)
                #expect(font.pointSize == CGFloat(format.size.rawValue) * palette.headingScale(depth))
            }
            for link in page.documentLinks {
                let offset = link.range.location
                let url = try #require(standard.attribute(.link, at: offset, effectiveRange: nil) as? String)
                #expect(styled.attribute(.link, at: offset, effectiveRange: nil) as? String == url)
                #expect(page.link(at: offset) == .document(link.key))
            }
            func foreground(_ text: String) throws -> NSColor {
                let index = (styled.string as NSString).range(of: text).location
                try #require(index != NSNotFound)
                return try #require(styled.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor)
            }
            #expect(try foreground("重点") == palette.emphasis)
            #expect(try foreground("示例") == palette.inlineCode)
            #expect(try foreground("引用") == palette.quote)
            #expect(try foreground("second") == palette.code)
            if theme == .cherry {
                #expect(try foreground("二级") == NSColor.white)
                #expect(try foreground("[[笔记]]") == NSColor.white)
            }
        }
    }

    @Test("多行围栏与引用仅在块首添加段前距，保留换行和缩进")
    func multilineBlocks() throws {
        let page = page()
        let format = ReadingFormat(size: .regular, serif: false, focus: true, dark: false, theme: .oneDark)
        let styled = format.render(page)
        func paragraph(_ text: String) throws -> NSParagraphStyle {
            let start = (styled.string as NSString).range(of: text).location
            try #require(start != NSNotFound)
            return try #require(styled.attribute(.paragraphStyle, at: start, effectiveRange: nil) as? NSParagraphStyle)
        }
        for (first, next) in [("引用", "续行"), ("first", "second")] {
            let head = try paragraph(first)
            let line = try paragraph(next)
            #expect(head.paragraphSpacingBefore > .zero && head.paragraphSpacing == .zero)
            #expect(line.paragraphSpacingBefore == .zero && line.paragraphSpacing == .zero)
            #expect(head.headIndent == line.headIndent && head.lineSpacing == line.lineSpacing)
        }
    }

    @Test("换主题时查找覆盖摘录高亮，清除后文档链接仍可用")
    func highlights() throws {
        let page = page()
        let hit = try #require(page.documentLinks.last).range
        let storage = NSTextStorage(string: page.text)
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        for theme in DocumentTheme.allCases {
            guard let palette = theme.palette else { continue }
            let format = ReadingFormat(size: .regular, serif: true, focus: false, dark: true, theme: theme)
            storage.setAttributedString(format.render(page))
            ReadingHighlight.apply(to: manager, marked: [hit], matches: [hit], current: hit, theme: theme)
            func color(_ key: NSAttributedString.Key) -> NSColor? {
                manager.temporaryAttribute(key, atCharacterIndex: hit.location, effectiveRange: nil) as? NSColor
            }
            #expect(color(.backgroundColor) == palette.selection)
            #expect(color(.foregroundColor) == palette.selectionText)
            ReadingHighlight.apply(to: manager, marked: [], matches: [], current: nil, theme: theme)
            #expect(color(.foregroundColor) == nil && color(.backgroundColor) == nil)
            #expect(storage.attribute(.link, at: hit.location, effectiveRange: nil) != nil)
        }
    }
}
