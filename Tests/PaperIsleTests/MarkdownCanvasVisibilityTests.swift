import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("编辑器 · 返回知识库与恢复")
struct MarkdownCanvasVisibilityTests {
    private enum Sample {
        static let heading = "## 章节\r\n"
        static let word = "正文𠮷"
        static let body = heading + word + "e\u{301}"
        static let marked = "组字"
        static let canvas = NSRect(x: .zero, y: .zero, width: 480, height: 320)
        static let timeLimit = Duration.seconds(5)
        static let retry = Duration.milliseconds(20)
    }

    @MainActor private final class Editor {
        let view = MarkdownTextView(frame: Sample.canvas)
        let session = MarkdownSession()
        var body: String
        var reads: Int = .zero

        init(_ text: String = Sample.body) {
            body = text
            view.isRichText = false
            view.allowsUndo = true
            view.string = text
            view.setSelectedRange(NSRange(location: text.utf16.count, length: .zero))
            view.delegate = session
            view.didUnmark = { [weak session] in session?.commit() }
            session.view = view
            show()
        }

        func show(visible: Bool = true, live: Bool = true, theme: DocumentTheme = .standard) {
            let binding = Binding(get: { [unowned self] in
                reads += 1
                return body
            }, set: { [unowned self] in body = $0 })
            // SwiftUI can sample the getter when constructing a binding.
            reads = .zero
            session.update(binding: binding, active: visible, theme: theme, live: live, visible: visible)
        }
    }

    @Test("隐藏后不读取正文或重排，恢复时保留选区和撤销并应用当前主题")
    func retainedEditor() throws {
        let edit = Editor()
        let range = (edit.body as NSString).range(of: Sample.word)
        try #require(range.location != NSNotFound)
        edit.view.setSelectedRange(range)
        edit.session.format(.strike)
        let latest = edit.body
        try #require(!latest.utf8.elementsEqual(Sample.body.utf8))
        let selected = edit.view.selectedRange()
        let active = edit.session.writingRevision
        edit.show(visible: false)
        #expect(edit.reads == .zero)
        #expect(!edit.view.isEditable)
        let hidden = edit.session.writingRevision
        #expect(active != hidden)
        edit.show(visible: false, live: false, theme: .oneDark)
        #expect(edit.reads == .zero)
        #expect(edit.session.writingRevision == hidden)
        #expect(edit.view.theme == .standard)
        #expect(edit.view.typography.plan != nil)
        edit.show(theme: .oneDark)
        #expect(edit.view.theme == .oneDark)
        #expect(edit.view.isEditable)
        #expect(edit.view.selectedRange() == selected)
        #expect(edit.view.string.utf8.elementsEqual(latest.utf8))
        edit.view.performHistory(redo: false)
        #expect(edit.body.utf8.elementsEqual(Sample.body.utf8))
        edit.view.performHistory(redo: true)
        #expect(edit.body.utf8.elementsEqual(latest.utf8))
    }

    @Test("隐藏期间外部改稿延后到恢复时逐字节核对，保留 Unicode 编码差异")
    func externalChange() throws {
        let edit = Editor()
        edit.show(visible: false)
        edit.body = Sample.body.precomposedStringWithCanonicalMapping
        try #require(!edit.body.utf8.elementsEqual(Sample.body.utf8))
        edit.show(visible: false, live: false)
        #expect(edit.reads == .zero)
        #expect(edit.view.string.utf8.elementsEqual(Sample.body.utf8))
        edit.show(live: false)
        #expect(edit.view.string.utf8.elementsEqual(edit.body.utf8))
        #expect(!edit.view.typography.live)
    }

    @Test("组字期间隐藏不会丢弃未提交文字，提交后按当前样式恢复")
    func composition() {
        let edit = Editor()
        edit.view.updatingMark = true
        edit.view.string = Sample.marked
        edit.session.commit()
        edit.show(visible: false, theme: .oneDark)
        #expect(edit.session.hasPendingInput)
        #expect(edit.reads == .zero)
        #expect(edit.body.utf8.elementsEqual(Sample.body.utf8))
        #expect(edit.view.string == Sample.marked)
        edit.view.updatingMark = false
        edit.session.commit()
        #expect(edit.view.theme == .standard)
        edit.show(theme: .oneDark)
        #expect(!edit.session.hasPendingInput)
        #expect(edit.body == Sample.marked)
        #expect(edit.view.theme == .oneDark)
    }

    @Test("离开时取消长文排版，重新显示后补排，后续切换复用完成的排版")
    func delayedLayout() async throws {
        let text = Sample.heading + String(repeating: Sample.word, count: LiveWritingMetrics.asyncThreshold)
        let edit = Editor(text)
        let selected = edit.view.selectedRange()
        edit.show(visible: false)
        try await Task.sleep(for: LiveWritingMetrics.settle + LiveWritingMetrics.settle)
        #expect(edit.view.typography.plan == nil)
        edit.show()
        let deadline = ContinuousClock.now + Sample.timeLimit
        while edit.view.typography.plan == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: Sample.retry)
        }
        try #require(edit.view.typography.plan != nil)
        edit.show(visible: false)
        edit.show()
        #expect(edit.view.typography.plan != nil)
        #expect(edit.view.selectedRange() == selected)
        #expect(edit.view.undoManager?.canUndo == false)
    }
}
