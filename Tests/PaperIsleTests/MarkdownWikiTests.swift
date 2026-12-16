import AppKit
import IsleCore
import struct SwiftUI.Binding
import Testing
@testable import PaperIsle

@Suite("Markdown 双向链接")
struct MarkdownWikiTests {
    private let original = Document(title: "本篇", body: "原文")
    private let target = Document(title: "交付记录", body: "正文")
    private let id = UUID()
    private let version = UUID()
    private func catalogue(_ documents: [Document], from source: Document? = nil,
                           id: UUID? = nil, revision: UUID? = nil) throws -> MarkdownWiki {
        let library = Library(id: id ?? self.id, name: "示例", revision: revision ?? version,
                              root: FileManager.default.temporaryDirectory.appending(path: self.id.uuidString),
                              documents: documents)
        return try #require(MarkdownWiki(original: source ?? original, library: library))
    }

    private func query(_ body: String, after prefix: String? = nil) -> MarkdownWikiQuery? {
        MarkdownWikiQuery(in: body, selection: NSRange(location: (prefix ?? body).utf16.count, length: .zero))
    }

    @Test("光标前的半个链接替换为完整引用，保留相邻文本和现有右括号")
    func insertion() throws {
        let source = try catalogue([original, target])
        let prefix = "𠮷 e\u{301}\r\n正文 [[交付"
        for closing in ["", "]", "]]"] {
            let body = prefix + closing + "。后文"
            let request = try #require(query(body, after: prefix))
            let hit = try #require(source.search(request.text).first)
            let edit = try source.edit(hit, request: request, body: body, selection: request.selection)
            let output = try edit.applying(to: body)
            let expected = "𠮷 e\u{301}\r\n正文 [[交付记录]]"
            #expect(output.utf8.elementsEqual((expected + "。后文").utf8))
            #expect(edit.selection == NSRange(location: expected.utf16.count, length: .zero))
            #expect(try WikiLinks.counts(in: output) == [target.title: 1])
            #expect(MarkdownWikiQuery.label(in: output, at: prefix.utf16.count) == target.title)
        }
    }

    @Test("空查询、精确标题与前缀排序，排除自身、非法标题和同名项")
    func ranking() throws {
        let middle = Document(title: "月度交付记录", body: "月度")
        let prefix = Document(title: "交付记录草稿", body: "进展")
        let a = Document(title: "Swift", body: "甲"), b = Document(title: "swift", body: "乙")
        let invalid = Document(title: "含[括号]", body: "无效")
        let source = try catalogue([original, target, middle, prefix, a, b, invalid])
        #expect(source.search("交付记录").map(\.id) == [target.id, prefix.id, middle.id])
        #expect(Set(source.search("").map(\.id)) == [target.id, prefix.id, middle.id])
        #expect(source.search("SWIFT").isEmpty && source.preview(label: "Swift") == nil)
        #expect(source.search("本篇").isEmpty && source.preview(label: "本篇") == nil)
        #expect(source.search("交付\n").isEmpty)
        #expect(query("[[")?.text == "")
        #expect(query("[[ 交付")?.text == "交付")
        let many = (0...MarkdownWikiPolicy.maximum).map { Document(title: "第\($0)项", body: "示例") }
        let results = try catalogue(many).search("")
        #expect(results.count == MarkdownWikiPolicy.maximum)
    }

    @Test("已绑定标签优先原有标识，目标移除时不指向同名替代文档")
    func preserveBinding() throws {
        var existing = original
        existing.references = [target.title: target.id]
        var renamed = target
        renamed.title = "归档记录"
        let namesake = Document(title: target.title, body: "替代")
        let linked = try catalogue([existing, renamed, namesake], from: existing)
        #expect(linked.preview(label: target.title)?.id == renamed.id)
        #expect(linked.search(target.title).isEmpty)
        let missing = try catalogue([existing, namesake], from: existing)
        #expect(missing.preview(label: target.title) == nil && missing.search(target.title).isEmpty)
        let fresh = try catalogue([namesake])
        #expect(fresh.preview(label: target.title)?.id == namesake.id)
    }

    @Test("切换库、版本或光标和新增同名项均拒绝旧候选")
    func staleResults() throws {
        let body = "看看 [[交付"
        let request = try #require(query(body))
        let source = try catalogue([target])
        let hit = try #require(source.search(request.text).first)
        let others = [
            try catalogue([target], id: UUID()),
            try catalogue([target], revision: UUID()),
            try catalogue([target, Document(title: target.title, body: "同名")]),
            try catalogue([])
        ]
        for changed in others {
            #expect(throws: Problem.self) {
                try changed.edit(hit, request: request, body: body, selection: request.selection)
            }
        }
        #expect(throws: Problem.self) {
            try source.edit(hit, request: request, body: body, selection: NSRange(location: .zero, length: .zero))
        }
    }

    @Test("换行、代码、选区、越界及不完整 Unicode 边界不接管按键")
    func guardedContexts() throws {
        for text in ["没有链接", "[无效", "[[一\r\n二", "[[标题]]", "[[中[文", "~~~\n[[标题",
                     "> ~~~\n> [[标题", "[[" + String(repeating: "字", count: Policy.maxQuery + 1)] {
            #expect(query(text) == nil)
        }
        let code = "\u{60}[[标题]]\u{60}"
        #expect(query("[[标题]]", after: "[[标") == nil)
        #expect(query(code, after: "\u{60}[[标题") == nil)
        #expect(MarkdownWikiQuery.label(in: code, at: 3) == nil)
        #expect(MarkdownWikiQuery.label(in: "~~~\n[[标题]]", at: 6) == nil)
        #expect(MarkdownWikiQuery.label(in: "正文", at: NSNotFound) == nil)
        let body = "[[𠮷"
        for range in [NSRange(location: 2, length: 2), NSRange(location: 3, length: 0),
                      NSRange(location: NSNotFound, length: 0), NSRange(location: -1, length: 0)] {
            #expect(MarkdownWikiQuery(in: body, selection: range) == nil)
        }
    }

    @Test("插入前核对整篇正文和关联数量上限")
    func limits() throws {
        let body = String(repeating: "字", count: Policy.maxNote - MarkdownWikiPolicy.opening.count) + "[["
        let source = try catalogue([target])
        let item = try #require(source.search("").first)
        let request = try #require(query(body))
        #expect(throws: Problem.self) {
            try source.edit(item, request: request, body: body, selection: request.selection)
        }
        let docs = (0..<Policy.maxReferences).map { Document(title: "文档\($0)", body: "示例") }
        let full = docs.map { "[[\($0.title)]]" }.joined(separator: "\n") + "\n[["
        let next = try #require(query(full))
        let many = try catalogue(docs + [target])
        #expect(throws: Problem.self) {
            try many.edit(item, request: next, body: full, selection: next.selection)
        }
    }
}

@MainActor
@Suite("编辑器双向链接输入")
struct MarkdownWikiInputTests {
    private enum Sample {
        static let body = "段落𠮷 [[标"
        static let title = "标题"
        static let result = "段落𠮷 [[标题]]"
        static let canvas = NSRect(x: .zero, y: .zero, width: 480, height: 320)
    }

    @MainActor private final class Editor {
        let view = MarkdownTextView(frame: Sample.canvas)
        let session = MarkdownSession()
        var body = Sample.body
        let source: MarkdownWiki
        let item: MarkdownWiki.Item
        let request: MarkdownWikiQuery

        init(mode: WritingMode) throws {
            let id = UUID()
            let article = Document(title: Sample.title, body: "说明")
            let library = Library(id: id, name: "示例", revision: UUID(),
                                  root: FileManager.default.temporaryDirectory.appending(path: id.uuidString),
                                  documents: [article])
            let model = try #require(MarkdownWiki(original: Document(title: "笔记", body: ""), library: library))
            let end = NSRange(location: Sample.body.utf16.count, length: .zero)
            source = model
            item = try #require(model.search(Sample.title).first)
            request = try #require(MarkdownWikiQuery(in: Sample.body, selection: end))
            view.isRichText = false
            view.allowsUndo = true
            view.string = body
            view.delegate = session
            session.view = view
            session.mode = mode
            view.setSelectedRange(end)
            session.update(binding: Binding(get: { [unowned self] in body }, set: { [unowned self] in body = $0 }),
                           active: true, theme: .standard, live: mode == .live)
        }

        func insert() { session.insertWiki(item, request: request, in: source) }
    }

    @Test("即时、源码、分栏插入都只产生一次可撤销编辑")
    func undo() throws {
        for mode in [WritingMode.live, .source, .split] {
            let editor = try Editor(mode: mode)
            editor.insert()
            #expect(editor.body == Sample.result && editor.view.string == Sample.result)
            #expect(editor.view.selectedRange().location == Sample.result.utf16.count)
            editor.view.performHistory(redo: false)
            #expect(editor.body == Sample.body && editor.view.string == Sample.body)
            editor.view.performHistory(redo: true)
            #expect(editor.body == Sample.result && editor.view.string == Sample.result)
        }
    }

    @Test("输入法组字、失焦、光标变化和预览态不会插入或接管回车")
    func markedAndStale() throws {
        let editor = try Editor(mode: .live)
        editor.view.updatingMark = true
        editor.insert()
        #expect(editor.body == Sample.body)
        let handled = editor.session.textView(editor.view, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(!handled)
        editor.view.updatingMark = false
        editor.view.isEditable = false
        editor.insert()
        #expect(editor.body == Sample.body)
        editor.view.isEditable = true
        editor.view.setSelectedRange(NSRange(location: .zero, length: .zero))
        editor.insert()
        #expect(editor.body == Sample.body)
        let preview = try Editor(mode: .preview)
        preview.insert()
        #expect(preview.body == Sample.body)
    }
}
