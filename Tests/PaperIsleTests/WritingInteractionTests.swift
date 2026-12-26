import AppKit
import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

@MainActor
@Suite("写作工作区 · 键盘、代码块与状态隔离")
struct WritingInteractionTests {
    private enum Sample {
        static let marker = "~~~"
        static let body = "func main() {\r\n    println(\"中文\")\r\n}"
        static let source = "前言\r\n" + marker + "go\r\n" + body + "\r\n" + marker + "\r\n结束"
        static let bounds = NSRect(x: .zero, y: .zero, width: 560, height: 430)
    }

    @MainActor private final class Page {
        let session = MarkdownSession()
        let view = MarkdownTextView(frame: Sample.bounds)
        var body: String
        init(_ text: String, live: Bool = true) {
            body = text
            view.isRichText = false
            view.allowsUndo = true
            view.string = text
            view.delegate = session
            view.setSelectedRange(NSRange(location: text.utf16.count, length: .zero))
            session.view = view
            session.update(binding: Binding(get: { [unowned self] in body }, set: { [unowned self] in body = $0 }),
                           active: true, theme: .standard, live: live)
        }
    }

    @Test("语言切换只改标签，保留围栏、换行、选择与撤销，旧菜单无效")
    func changeLanguage() throws {
        let page = Page(Sample.source)
        let block = try #require(page.view.typography.plan?.codeBlocks.first)
        let selection = (page.body as NSString).range(of: "中文")
        page.view.setSelectedRange(selection)
        let request = MarkdownCodeAction.Request(revision: page.session.writingRevision,
                                                  opening: block.opening, action: .language("swift"))
        page.session.editCode(request)
        let changed = Sample.source.replacingOccurrences(of: "~~~go", with: "~~~swift")
        #expect(page.body.utf8.elementsEqual(changed.utf8))
        #expect(page.view.selectedRange() == (changed as NSString).range(of: "中文"))
        page.session.editCode(request)
        #expect(page.body == changed && page.session.issue != nil)
        page.view.performHistory(redo: false)
        #expect(page.body == Sample.source)
        page.view.performHistory(redo: true)
        #expect(page.body == changed)
    }

    @Test("复制到隔离剪贴板，保留内部 CRLF，不写语言与分隔符")
    func copyAndRejectStale() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let page = Page(Sample.source)
        let block = try #require(page.view.typography.plan?.codeBlocks.first)
        let copy = MarkdownCodeAction.Request(revision: page.session.writingRevision, opening: block.opening, action: .copy)
        page.session.editCode(copy, pasteboard: board)
        #expect(board.string(forType: .string) == Sample.body)
        #expect(page.body == Sample.source && page.view.undoManager?.canUndo != true)
        page.view.updatingMark = true
        page.session.editCode(.init(revision: page.session.writingRevision, opening: block.opening,
                                    action: .language("python")), pasteboard: board)
        #expect(page.body == Sample.source)
    }

    @Test("无语言、附加选项、不完整围栏、非法语言名")
    func attributes() throws {
        let bare = "~~~~\n行\n~~~~"
        let block = try #require(try LiveMarkdown(bare).codeBlocks.first)
        let at = NSRange(location: .zero, length: .zero)
        let edit = try MarkdownCodeAction.change(in: bare, block: block, to: "sh", selection: at)
        #expect(try edit.applying(to: bare) == "~~~~sh\n行\n~~~~")
        #expect(throws: (any Error).self) {
            try MarkdownCodeAction.change(in: bare, block: block, to: "go\n", selection: at)
        }
        let extra = "~~~go title=示例\n行\n~~~"
        let tagged = try #require(try LiveMarkdown(extra).codeBlocks.first)
        let replace = try MarkdownCodeAction.change(in: extra, block: tagged, to: "swift", selection: at)
        #expect(try replace.applying(to: extra) == "~~~swift title=示例\n行\n~~~")
        #expect(throws: (any Error).self) {
            try MarkdownCodeAction.change(in: extra, block: tagged, to: "", selection: at)
        }
        #expect(try LiveMarkdown("~~~go\n未结束").codeBlocks.isEmpty)
    }

    @Test("花括号间回车缩进，正文与源码模式不拦截")
    func codeIndent() throws {
        let page = Page("~~~go\r\n\tfunc f() {}\r\n~~~")
        let cursor = (page.body as NSString).range(of: "}").location
        page.view.setSelectedRange(NSRange(location: cursor, length: .zero))
        page.view.insertNewline(nil)
        #expect(page.body == "~~~go\r\n\tfunc f() {\r\n\t\t\r\n\t}\r\n~~~")
        let plain = Page("普通正文 {")
        #expect(!plain.session.continueLine())
        #expect(!Page(Sample.source, live: false).session.continueLine())
    }

    @Test("插入有序项只推移连续编号，遇到另一组停止")
    func continueOrdered() throws {
        let prefix = "009. 第一行"
        let text = prefix + "\r\n010. 第二行\r\n011. 第三行\r\n2. 重新编号"
        let page = Page(text)
        page.view.setSelectedRange(.init(location: prefix.utf16.count, length: .zero))
        page.view.insertNewline(nil)
        #expect(page.body == prefix + "\r\n010. \r\n011. 第二行\r\n012. 第三行\r\n2. 重新编号")
        #expect(page.view.selectedRange().location == (prefix + "\r\n010. ").utf16.count)
        page.view.performHistory(redo: false)
        #expect(page.body == text)
    }

    @Test("列表键盘编辑可撤销，不碰输入法缓冲和源码")
    func listCommands() {
        let source = "- 甲\r\n- 乙"
        let page = Page(source)
        page.view.setSelectedRange(NSRange(location: .zero, length: source.utf16.count))
        page.view.insertTab(nil)
        #expect(page.body == "  - 甲\r\n  - 乙")
        page.view.insertBacktab(nil)
        #expect(page.body == source)
        page.view.updatingMark = true
        #expect(!page.session.indentList(outdent: false))
        #expect(page.body == source)
        #expect(!Page(source, live: false).session.indentList(outdent: false))
    }

    @Test("双链优先匹配标题，可按目录和标签查找，仍然排除同名目标")
    func wikiContext() throws {
        let folder = LibraryFolder(name: "基础语法")
        let note = IsleCore.Document(title: "循环", body: "文档", folderID: folder.id, tags: ["练习"])
        let direct = IsleCore.Document(title: "练习", body: "文档")
        let source = IsleCore.Document(title: "源文档", body: "")
        let library = Library(id: UUID(), name: "示例", revision: UUID(), root: FileManager.default.temporaryDirectory,
                              documents: [source, note, direct], folders: [folder])
        let wiki = try #require(MarkdownWiki(original: source, library: library))
        #expect(wiki.search("语法").map(\.id) == [note.id])
        #expect(wiki.search("练习").map(\.id) == [direct.id, note.id])
        let input = "[[基础"
        let selection = NSRange(location: input.utf16.count, length: .zero)
        let request = try #require(MarkdownWikiQuery(in: input, selection: selection))
        let item = try #require(wiki.search(request.text).first)
        let edit = try wiki.edit(item, request: request, body: input, selection: selection)
        #expect(try edit.applying(to: input) == "[[循环]]")
    }

    @Test("窄窗口保留编辑区，标签超过可读宽度才出现切换按钮")
    func widths() {
        let edge = TabLayout.minimumWidth * 3 + TabLayout.gap * 2 + TabLayout.rule * 2
        #expect(!TabLayout.overflows(available: edge, count: 3))
        #expect(TabLayout.overflows(available: edge - 1, count: 3))
        #expect(!TabLayout.overflows(available: .nan, count: 1))
        for width in [Desktop.minSize.width, Desktop.launchSize.width] {
            let ref = ReferencePolicy.width(total: width, preferred: .greatestFiniteMagnitude, split: true)
            let available = width - ref - ReferencePolicy.divider
            #expect(ref >= ReferencePolicy.rightMinimum && available >= WritingPaneLayout.minimumEditor)
            if width == Desktop.launchSize.width { #expect(available >= WritingPaneLayout.minimumSplit) }
        }
    }

    @Test("代码标题操作区命中语言菜单和右侧复制按钮")
    func codeHitRegions() throws {
        _ = NSApplication.shared
        let page = Page(Sample.source)
        let window = NSWindow(contentRect: Sample.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = page.view
        window.layoutIfNeeded()
        let block = try #require(page.view.typography.plan?.codeBlocks.first)
        let frame = try #require(block.bounds(in: page.view))
        func menu(at x: CGFloat) throws -> NSMenu? {
            let point = page.view.convert(NSPoint(x: x, y: frame.minY + CodeSurface.header / 2), to: nil)
            let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: .zero, clickCount: 1, pressure: 1))
            return page.view.codeMenu(for: event, headerOnly: true)
        }
        let language = try #require(try menu(at: frame.minX + CodeSurface.horizontal))
        #expect(language.item(withTitle: "go")?.state == .on)
        let copy = try #require(try menu(at: frame.maxX - MarkdownCodeAction.copyWidth / 2))
        #expect(copy.items.map(\.title) == [MarkdownCodeAction.copy])
        page.view.setSelectedRange(.init(location: block.opening.location, length: .zero))
        #expect(try menu(at: frame.minX + CodeSurface.horizontal) == nil)
    }

    @Test("混合多行选区按 Tab 不会丢失普通段落")
    func mixedList() {
        let input = "正文\n- 第二行"
        let page = Page(input)
        page.view.setSelectedRange(NSRange(location: .zero, length: input.utf16.count))
        page.view.insertTab(nil)
        #expect(page.body == input)
    }

}
