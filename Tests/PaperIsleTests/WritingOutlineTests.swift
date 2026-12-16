import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("写作大纲与正文定位")
struct WritingOutlineTests {
    private enum Sample {
        static let first = DocumentMetrics.firstHeading, second = 2
        static let prefix = "# ", nested = "  ##\t ", repeated = "章节𠮷e\u{301}"
        static let crlf = "\r\n", lf = "\n", cr = "\r", separator = "\u{2028}"
        static let intro = "序言\u{1F44D}\u{1F3FD}" + crlf
        static let firstLine = prefix + repeated + crlf
        static let middle = intro + firstLine + "正文" + cr
        static let secondLine = nested + "**" + repeated + "**  " + separator
        static let deepest = String(repeating: String(ReadingPolicy.headingPrefix), count: ReadingPolicy.maxHeadingDepth)
        static let last = deepest + " 附录"
        static let note = middle + secondLine + last
        static let linkTitle = "说明", destination = "https://example.invalid/outline"
        static let linkPrefix = prefix + "["
        static let inline = linkPrefix + linkTitle + " **重点**](" + destination + ") ~~旧~~ \u{60}a*b\u{60}"
        static let visible = "说明 重点 旧 a*b"
        static let code = String(repeating: MarkdownFormat.code.rawValue, count: 3)
        static let table = ["| # 项目 | 标记 |", "| --- | --- |", "| # 伪标题 | ## 列 |"].joined(separator: lf)
        static let ignored = [
            "", "只有正文", prefix, " ##  \t", deepest + "# 太深", "#缺空格", "> # 引用", "- # 列表",
            [code + "markdown", "# 示例", code].joined(separator: crlf),
            ["~~~~", "~~~", "## 仍在代码里"].joined(separator: lf), table
        ]
        static let composed = "# \u{E9}", decomposed = "# e\u{301}"
        static let frame = NSRect(x: .zero, y: .zero, width: 440, height: 250)
        static let long = String(repeating: firstLine, count: LiveWritingMetrics.asyncThreshold / firstLine.utf16.count + second)
        static let invalid = "控制\u{0}字符"
        static let suffix = "附录"
    }
    private typealias S = Sample

    @Test("空标题、无效标题、引用、代码围栏和表格内文字不生成大纲")
    func ignoreNonHeadings() throws {
        for input in S.ignored {
            let index = try WritingOutlineIndex(input)
            #expect(index.entries.isEmpty)
            #expect(index.section(at: .zero) == nil)
        }
        let input = [S.table, S.firstLine, S.table].joined(separator: S.crlf)
        let index = try WritingOutlineIndex(input)
        #expect(index.entries.map(\.label) == [S.repeated])
        #expect(index.entries.first?.id == (S.table + S.crlf).utf16.count)
    }

    @Test("按绝对 UTF-16 位置区分同名标题，保留缩进、混合换行和组合字符")
    func repeatedHeadings() throws {
        let index = try WritingOutlineIndex(S.note)
        let last = (S.middle + S.secondLine).utf16.count
        #expect(index.entries.map(\.label) == [S.repeated, S.repeated, S.suffix])
        #expect(index.entries.map(\.level) == [S.first, S.second, ReadingPolicy.maxHeadingDepth])
        #expect(index.entries.map(\.id) == [S.intro.utf16.count, S.middle.utf16.count, last])
        #expect(index.entries.map(\.caret.location) == [
            (S.intro + S.prefix).utf16.count, (S.middle + S.nested + "**").utf16.count,
            last + S.deepest.utf16.count + S.first
        ])
        for entry in index.entries {
            #expect(entry.caret.length == .zero)
            try MarkdownPolicy.check(entry.caret, in: S.note)
            #expect(index.section(at: entry.id) == entry)
            #expect(index.section(at: entry.caret.location) == entry)
        }
        #expect(index.section(at: .zero) == nil)
        #expect(index.section(at: S.middle.utf16.count - S.first)?.label == S.repeated)
        #expect(index.section(at: S.note.utf16.count)?.label == S.suffix)
        #expect(index.section(at: NSNotFound) == nil)
        #expect(index.section(at: -S.first) == nil)
    }

    @Test("只显示链接标签和可见行内文本，跳过开头标记与隐藏地址")
    func inlineText() throws {
        let index = try WritingOutlineIndex(S.inline)
        let first = try #require(index.entries.first)
        #expect(first.label == S.visible)
        #expect(first.caret.location == S.linkPrefix.utf16.count)
        #expect(!first.label.contains(S.destination))
    }

    @MainActor
    @Test("点击第二个同名标题只移动光标，组词、只读、脱离会话和正文变化时拒绝跳转")
    func nativeJump() throws {
        let session = MarkdownSession()
        let view = MarkdownTextView(frame: S.frame)
        view.isRichText = false
        view.allowsUndo = true
        view.string = S.note
        view.delegate = session
        session.view = view
        session.update(binding: .constant(S.note), active: true, theme: .standard, live: true)
        let index = try WritingOutlineIndex(S.note)
        let target = try #require(index.entries.first(where: { $0.id == S.middle.utf16.count }))
        let original = NSRange(location: .zero, length: .zero)
        view.setSelectedRange(original)
        view.updatingMark = true
        #expect(!index.jump(to: target.id, in: session))
        view.updatingMark = false
        view.isEditable = false
        #expect(!index.jump(to: target.id, in: session))
        view.isEditable = true
        view.delegate = nil
        #expect(!index.jump(to: target.id, in: session))
        view.delegate = session
        #expect(!index.jump(to: NSNotFound, in: session))
        #expect(view.selectedRange() == original)
        #expect(index.jump(to: target.id, in: session))
        #expect(view.selectedRange() == target.caret)
        #expect(view.string.utf8.elementsEqual(S.note.utf8))
        #expect(view.undoManager?.canUndo == false)
        view.string = S.intro + S.note
        #expect(!index.jump(to: target.id, in: session))
    }

    @Test("规范等价的不同字节也使旧索引失效，长正文可定位最后一个标题")
    func revisionsAndLength() throws {
        let index = try WritingOutlineIndex(S.composed)
        #expect(S.composed == S.decomposed)
        #expect(index.matches(S.composed))
        #expect(!index.matches(S.decomposed))
        let long = try WritingOutlineIndex(S.long)
        #expect(long.entries.last?.id == S.long.utf16.count - S.firstLine.utf16.count)
        #expect(long.section(at: S.long.utf16.count) == long.entries.last)
        #expect(throws: Problem.self) { try WritingOutlineIndex(S.invalid) }
        let excess = String(repeating: S.suffix, count: Policy.maxNote)
        #expect(throws: Problem.self) { try WritingOutlineIndex(excess) }
    }

    @Test("取消的长文解析不发布部分目录")
    func cancelled() async {
        let job = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try WritingOutlineIndex(S.long)
        }
        await #expect(throws: CancellationError.self) { try await job.value }
    }
}
