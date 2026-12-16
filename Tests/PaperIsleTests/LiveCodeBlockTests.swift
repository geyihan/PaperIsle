import AppKit
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
@Suite("Markdown 代码块排版")
struct LiveCodeBlockTests {
    private enum Sample {
        static let tick = "\u{60}\u{60}\u{60}", other = "~~~~", crlf = "\r\n"
        static let language = "sh", command = "echo", note = "# 备注", string = "\"测试 # 𠮷\""
        static let opening = tick + language
        static let line = [command, string, note].joined(separator: " ")
        static let ending = "下文"
        static let source = ["## 准备", "", opening, line, tick, "", ending].joined(separator: crlf)
        static let digest = String(repeating: "a", count: 64)
        static let bounds = NSRect(x: .zero, y: .zero, width: 500, height: 360)
    }

    private func editor(_ text: String = Sample.source) -> MarkdownTextView {
        let view = MarkdownTextView(frame: Sample.bounds)
        view.isRichText = false
        view.allowsUndo = true
        view.string = text
        view.setSelectedRange(NSRange(location: text.utf16.count, length: .zero))
        view.typography.update(view, live: true, finding: false)
        return view
    }

    @Test("成对折叠反引号和波浪线，保留 CRLF、表情和末行坐标")
    func pairs() throws {
        let body = Sample.source + "\n" + Sample.other + "C++\nint i = 10;\n" + Sample.other
        let plan = try LiveMarkdown(body)
        #expect(plan.codeBlocks.map(\.language) == [Sample.language, "c++"])
        let first = try #require(plan.codeBlocks.first)
        let last = try #require(plan.codeBlocks.last)
        #expect(NSMaxRange(last.range) == body.utf16.count)
        let text = body as NSString
        #expect(text.substring(with: first.opening) == Sample.opening + Sample.crlf)
        #expect(text.substring(with: first.closing) == Sample.tick + Sample.crlf)
        #expect(first.tokens.map { text.substring(with: $0.range) } == [Sample.command, Sample.string, Sample.note])
        #expect(first.tokens.map(\.role) == [.command, .string, .comment])
    }

    @Test("不配对的短围栏、带语言的伪结尾和引用内的代码仍按原文显示")
    func incomplete() throws {
        let nested = [Sample.opening, Sample.command, Sample.tick].map { "> " + $0 }
        let body = (nested + ["", Sample.other, "~~~", Sample.other + "python", Sample.tick]).joined(separator: "\n")
        let plan = try LiveMarkdown(body)
        #expect(plan.codeBlocks.isEmpty)
        #expect(plan.spacers.allSatisfy { $0.kind == .blank })
        #expect(CodeSyntax.language((Sample.tick + "<invalid>")[...]) == nil)
        #expect(CodeSyntax.language((Sample.tick + String(repeating: "a", count: 100))[...]) == nil)
    }

    @Test("普通代码保持字面量，非法范围或超长行不会染到其他段落")
    func safety() {
        let text = "value = 42" as NSString
        let full = NSRange(location: .zero, length: text.length)
        #expect(CodeSyntax.tokens(in: text, range: full, language: nil).isEmpty)
        for invalid in [NSRange(location: NSNotFound, length: 1), NSRange(location: -1, length: 2),
                        NSRange(location: 1, length: Int.max)] {
            #expect(CodeSyntax.tokens(in: text, range: invalid, language: Sample.language).isEmpty)
        }
        let lines = String(repeating: "0", count: 10_000) + "\n" + Sample.command
        let tokens = CodeSyntax.tokens(in: lines as NSString, range: NSRange(location: .zero, length: lines.utf16.count),
                                       language: Sample.language)
        #expect(tokens.map(\.role) == [.command])
        #expect(tokens.first?.range == (lines as NSString).range(of: Sample.command))
    }

    @Test("光标进入围栏、正文查找和源码切换只影响显示，不增撤销记录")
    func reveal() throws {
        let view = editor()
        let storage = try #require(view.textStorage)
        let block = try #require(view.typography.plan?.codeBlocks.first)
        func hidden(_ line: NSRange) -> Bool {
            storage.attribute(.foregroundColor, at: line.location, effectiveRange: nil) as? NSColor == .clear
        }
        #expect(hidden(block.opening) && hidden(block.closing))
        view.setSelectedRange(NSRange(location: block.opening.location + Sample.tick.utf16.count, length: .zero))
        view.typography.reveal(in: view)
        #expect(!hidden(block.opening) && hidden(block.closing))
        let selection = (Sample.source as NSString).range(of: Sample.command)
        view.setSelectedRange(selection)
        view.typography.reveal(in: view)
        #expect(hidden(block.opening) && hidden(block.closing))
        view.typography.update(view, live: true, finding: true)
        #expect(!hidden(block.opening) && !hidden(block.closing))
        view.typography.update(view, live: true, finding: false)
        #expect(hidden(block.opening) && hidden(block.closing))
        view.typography.update(view, live: false, finding: false)
        #expect(!hidden(block.opening) && !hidden(block.closing))
        #expect(view.selectedRange() == selection)
        #expect(view.string.utf8.elementsEqual(Sample.source.utf8))
        #expect(view.undoManager?.canUndo == false)
    }

    @Test("空段压缩后仍可进入输入，代码段和空白间隔的样式不混用")
    func spacing() throws {
        let view = editor()
        let plan = try #require(view.typography.plan)
        let storage = try #require(view.textStorage)
        let blank = try #require(plan.spacers.first { $0.kind == .blank })
        let block = try #require(plan.codeBlocks.first)
        func style(_ offset: Int) throws -> NSParagraphStyle {
            try #require(storage.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle)
        }
        #expect(try style(blank.range.location).maximumLineHeight == CodeSurface.blank)
        #expect(try style(block.opening.location).minimumLineHeight == CodeSurface.header)
        #expect(try style(NSMaxRange(block.opening)).headIndent == CodeSurface.horizontal)
        view.setSelectedRange(NSRange(location: blank.range.location, length: .zero))
        view.typography.reveal(in: view)
        #expect(try style(blank.range.location).maximumLineHeight == .zero)
        #expect(view.string.utf8.elementsEqual(Sample.source.utf8))
    }

    @Test("预览分离连续图片行，保留前后正文、阅读锚点及长代码内的字面链接")
    func adjacentPictures() throws {
        let source = Source(name: "示例.png", digest: Sample.digest, segments: [])
        let path = try #require(NoteImage.path(for: source))
        let image = "![示例](\(path))"
        let words = ["𠮷字说明", "第二行"]
        let before = words.joined(separator: ReadingPolicy.separator)
        let code = String(repeating: Sample.command, count: LiveWritingMetrics.asyncThreshold)
        let lines = words + [image, image, Sample.ending, Sample.opening, code, image, Sample.tick]
        let body = lines.joined(separator: Sample.crlf)
        let preview = MarkdownPreviewBlock.parse(body)
        #expect(preview.map(\.id) == Array(preview.indices))
        let parts = preview.compactMap(\.paragraph)
        #expect(parts.filter { $0.role == .body }.map(\.text) == [before, image, image, Sample.ending])
        #expect(parts.last?.role == .code)
        #expect(parts.last?.text == code + ReadingPolicy.separator + image)
        let reader = Paragraph.parse(body)
        #expect(reader.first?.text == [before, image, image, Sample.ending].joined(separator: ReadingPolicy.separator))
    }

    @Test("原件连续代码行合成同一块，后续同语言块重新起段，每行仍可定位")
    func original() throws {
        let rows = [Sample.opening, Sample.line, Sample.command, Sample.tick, Sample.opening, Sample.command, Sample.tick]
        let segments = rows.enumerated().map { Segment(locator: String($0.offset), text: $0.element) }
        let source = Source(name: "步骤.md", digest: "example", segments: segments)
        let doc = Document(title: "测试笔记", body: "", sources: [source])
        let library = Library(id: UUID(), name: "示例", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [doc])
        let page = ReadingPage(entry: Entry(library: library, mode: .readOnly, doc: doc), sourceID: source.id)
        let code = page.runs.filter { $0.style == .code }
        #expect(code.map(\.continuesCode) == [false, true, false])
        #expect(code.map { page.location(at: $0.range.location) } == ["1", "2", "5"])
        let text = ReadingFormat(size: .regular, serif: false, focus: true, dark: false).render(page)
        for row in code {
            let paragraph = try #require(text.attribute(.paragraphStyle, at: row.range.location, effectiveRange: nil)
                                         as? NSParagraphStyle)
            #expect((paragraph.paragraphSpacingBefore == .zero) == row.continuesCode)
        }
    }

    @Test("阅读与写作使用同一语言和着色，渲染结果不保存代码围栏或额外标签")
    func reading() throws {
        let doc = Document(title: "测试笔记", body: Sample.source)
        let library = Library(id: UUID(), name: "示例", revision: UUID(),
                              root: FileManager.default.temporaryDirectory, documents: [doc])
        let page = ReadingPage(entry: Entry(library: library, mode: .readOnly, doc: doc), sourceID: nil)
        let code = try #require(page.runs.first { $0.style == .code })
        #expect(code.language == Sample.language)
        #expect((page.text as NSString).substring(with: code.range) == Sample.line)
        #expect(page.runs.filter { $0.style != .code }.allSatisfy { $0.language == nil })
        for theme in DocumentTheme.allCases {
            let reader = ReadingFormat(size: .regular, serif: false, focus: false, dark: false, theme: theme)
            let display = reader.render(page)
            #expect(display.string == page.text)
            let ink = display.attribute(.foregroundColor, at: code.range.location, effectiveRange: nil) as? NSColor
            let comment = (display.string as NSString).range(of: Sample.note)
            let note = display.attribute(.foregroundColor, at: comment.location, effectiveRange: nil) as? NSColor
            #expect(ink != nil && note != nil && ink != note)
        }
    }
}
