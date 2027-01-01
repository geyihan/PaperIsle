import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("长文输入与局部排版")
struct MarkdownIncrementalTests {
    private enum Sample {
        static let sizes = [10_000, 20_000, Policy.maxNote]
        static let iterations = 10
        static let samples = 20
        static let alternate = 2
        static let percentile = 0.95
        static let line = String(repeating: "文", count: 80) + "\n"
        static let unit = 1
        static let character = "文"
        static let replacement = "改"
        static let empty = ""
        static let accent = "\u{301}"
        static let invalid = "\u{0}"
        static let supplementary = "𠮷"
        static let first = "# 起点\r\n\r\n"
        static let row = "正文 **加粗** 普通\r\n"
        static let tail = "## 末尾"
        static let long = first + String(repeating: row, count: LiveWritingMetrics.asyncThreshold / row.count + unit) + tail
        static let paragraph = "段落\r\n"
        static let softBreak = "## 标题\u{2028}正文检查\n"
        static let fenced = "\n~~~swift\nlet example = 1\n~~~\n"
        static let table = "\n| 数据 | 数量 |\n| --- | --- |\n| 合计 | 甲 |\n"
        static let canvas = NSRect(x: .zero, y: .zero, width: 480, height: 320)
        static let timeout = Duration.seconds(5)
    }

    @Test("组合重音、换行和非 BMP 字符跨越保守上界时仍按实际字数判断")
    func boundaries() throws {
        let prefix = String(repeating: Sample.character, count: Policy.maxNote - Sample.unit)
        for (last, insertion) in [("e", Sample.accent), ("\r", "\n"), (Sample.supplementary, Sample.empty),
                                  (Sample.character, Sample.replacement), (Sample.character, Sample.invalid)] {
            let body = (prefix + last) as NSString
            let end = NSRange(location: body.length, length: .zero)
            let expected = body.replacingCharacters(in: end, with: insertion)
            let accepted = (try? MarkdownPolicy.preflight(body, range: end, replacement: insertion)) != nil
            #expect(accepted == (expected.count <= Policy.maxNote && expected.rangeOfCharacter(from: MarkdownPolicy.invalid) == nil))
        }
        let body = Sample.row as NSString
        for invalid in [NSRange(location: NSNotFound, length: .zero), NSRange(location: .zero, length: Int.max),
                        NSRange(location: -Sample.unit, length: .zero), NSRange(location: .zero, length: -Sample.unit)] {
            #expect(throws: Problem.self) {
                try MarkdownPolicy.preflight(body, range: invalid, replacement: Sample.empty)
            }
        }
        #expect(throws: Problem.self) {
            try MarkdownPolicy.preflight(body, range: NSRange(), replacement: Sample.invalid)
        }
    }

    @Test("一万、两万和四万字的普通替换与旧校验对照，提交仍复核最终原文")
    func inputBudgets() throws {
        for size in Sample.sizes {
            let body = String(repeating: Sample.character, count: size) as NSString
            let range = NSRange(location: body.length - Sample.unit, length: Sample.unit)
            let result = body.replacingCharacters(in: range, with: Sample.replacement)
            let legacy = ContinuousClock.now
            for _ in .zero..<Sample.iterations {
                for text in [body.replacingCharacters(in: range, with: Sample.replacement), result] {
                    guard text.utf8.count <= Policy.maxRecord, text.count <= Policy.maxNote,
                          text.rangeOfCharacter(from: MarkdownPolicy.invalid) == nil else { throw MarkdownPolicy.limit }
                }
            }
            let current = ContinuousClock.now
            for _ in .zero..<Sample.iterations {
                try MarkdownPolicy.preflight(body, range: range, replacement: Sample.replacement)
                try MarkdownPolicy.validate(result)
            }
            let elapsed = current.duration(to: .now)
            #expect(result.count == size)
            print("Markdown validation size=\(size), n=\(Sample.iterations), previous=\(legacy.duration(to: current)), current=\(elapsed)")
        }
    }

    private func render(_ view: MarkdownTextView) async throws {
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: .zero))
        view.typography.update(view, live: true, finding: false)
        let deadline = ContinuousClock.now + Sample.timeout
        while view.typography.plan == nil && ContinuousClock.now < deadline {
            try Task.checkCancellation()
            await Task.yield()
        }
        try #require(view.typography.plan != nil)
    }

    @MainActor private final class Draft {
        var value: String
        init(size: Int) {
            let row = Sample.line
            let padding = String(repeating: Sample.character, count: size % row.count)
            value = String(repeating: row, count: size / row.count) + padding
        }
    }

    @Test("从原生替换到绑定回写，长文连续输入、拒绝越界与撤销")
    func nativeInput() async throws {
        for size in Sample.sizes {
            let draft = Draft(size: size)
            let original = draft.value
            let view = MarkdownTextView(frame: Sample.canvas)
            view.isRichText = false
            view.allowsUndo = true
            view.string = original
            let session = MarkdownSession()
            session.view = view
            view.delegate = session
            session.update(binding: Binding(get: { draft.value }, set: { draft.value = $0 }),
                           active: true, theme: .standard, live: true)
            try await render(view)
            let target = NSRange(location: size - Sample.unit, length: Sample.unit)
            var timings = [Duration]()
            for index in .zero..<Sample.samples {
                view.breakUndoCoalescing()
                let character = index.isMultiple(of: Sample.alternate) ? Sample.replacement : Sample.character
                let start = ContinuousClock.now
                view.insertText(character, replacementRange: target)
                timings.append(start.duration(to: .now))
                #expect(draft.value.hasSuffix(character))
                #expect(session.issue == nil)
            }
            let rank = Int(ceil(Double(timings.count) * Sample.percentile)) - Sample.unit
            print("Markdown native input size=\(size), n=\(timings.count), p95=\(timings.sorted()[rank])")
            #expect(draft.value.utf8.elementsEqual(original.utf8))
            // A native undo group can span the entire synchronous burst above.
            view.breakUndoCoalescing()
            view.undoManager?.removeAllActions()
            view.insertText(Sample.replacement, replacementRange: target)
            if size == Policy.maxNote {
                let end = NSRange(location: size, length: .zero)
                #expect(!session.textView(view, shouldChangeTextIn: end, replacementString: Sample.character))
            }
            #expect(draft.value.hasSuffix(Sample.replacement))
            view.performHistory(redo: false)
            #expect(draft.value.utf8.elementsEqual(original.utf8))
            view.performHistory(redo: true)
            #expect(draft.value.hasSuffix(Sample.replacement))
            view.typography.stop()
        }
    }

    @Test("连续向前编辑、插入换行及合并段落后，局部属性与新窗口全文排版相同")
    func partialPaint() async throws {
        let view = MarkdownTextView(frame: Sample.canvas)
        view.isRichText = false
        view.string = Sample.long
        try await render(view)
        let storage = try #require(view.textStorage)
        let offset = Sample.first.utf16.count + Sample.row.utf16.count
        let next = NSRange(location: offset + Sample.row.utf16.count, length: Sample.unit)
        storage.replaceCharacters(in: next, with: Sample.paragraph)
        view.typography.update(view, live: true, finding: false)
        let previous = NSRange(location: offset - Sample.unit, length: Sample.unit)
        storage.replaceCharacters(in: previous, with: Sample.empty)
        try await render(view)
        let range = try #require(view.typography.styledRange)
        #expect(range.length < storage.length)
        #expect(range.location <= previous.location)
        #expect(NSMaxRange(range) >= next.location)
        try await compareWithFullPaint(view)
    }

    private func compareWithFullPaint(_ view: MarkdownTextView) async throws {
        let storage = try #require(view.textStorage)
        let clean = MarkdownTextView(frame: Sample.canvas)
        clean.isRichText = false
        clean.string = view.string
        try await render(clean)
        let reference = try #require(clean.textStorage)
        #expect(storage.isEqual(to: reference))
    }

    @Test("软换行跨段落样式以及连续输入中开始组词都从完整原文恢复")
    func paragraphAndComposition() async throws {
        let view = MarkdownTextView(frame: Sample.canvas)
        view.isRichText = false
        view.string = Sample.softBreak + Sample.long
        try await render(view)
        let storage = try #require(view.textStorage)
        let index = (view.string as NSString).range(of: Sample.character).location
        try #require(index != NSNotFound)
        storage.replaceCharacters(in: NSRange(location: index, length: Sample.unit), with: Sample.replacement)
        try await render(view)
        #expect(view.typography.styledRange == NSRange(location: .zero, length: storage.length))
        try await compareWithFullPaint(view)

        let insertion = NSRange(location: Sample.softBreak.utf16.count + Sample.first.utf16.count, length: .zero)
        storage.replaceCharacters(in: insertion, with: Sample.character)
        view.typography.update(view, live: true, finding: false)
        view.typography.suspend()
        view.updatingMark = true
        storage.replaceCharacters(in: insertion, with: Sample.replacement)
        view.typography.update(view, live: true, finding: false)
        #expect(view.typography.plan == nil)
        view.updatingMark = false
        try await render(view)
        #expect(view.typography.styledRange == NSRange(location: .zero, length: storage.length))
        try await compareWithFullPaint(view)
    }

    @Test("代码块、表格、主题变化时回退全文排版")
    func fullPaint() async throws {
        let view = MarkdownTextView(frame: Sample.canvas)
        view.string = Sample.long
        try await render(view)
        let storage = try #require(view.textStorage)
        for suffix in [Sample.table, Sample.fenced, Sample.empty] {
            storage.replaceCharacters(in: NSRange(location: Sample.long.utf16.count,
                                                  length: storage.length - Sample.long.utf16.count), with: suffix)
            try await render(view)
            #expect(view.typography.styledRange == NSRange(location: .zero, length: storage.length))
        }
        storage.replaceCharacters(in: NSRange(location: .zero, length: Sample.unit), with: Sample.replacement)
        _ = view.applyTheme(.oneDark)
        try await render(view)
        #expect(view.typography.styledRange == NSRange(location: .zero, length: storage.length))
    }
}
