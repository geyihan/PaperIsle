import AppKit
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("TaskPaper 本机双向转换面板", .serialized)
@MainActor
struct TaskPaperSheetTests {
    private enum Example {
        static let markdown = "# 交付\n- [x] 复核"
        static let taskPaper = "交付:\n\t- 复核 @done"
        static let note = "说明\n- 新增 @custom(value)"
        static let invalid = "交付:\n\t- 复核 @due(2027-02-30)"
        static let initial = "- 𠮷野"
    }

    private func editor(_ session: TaskPaperSession) -> NSTextView {
        _ = NSApplication.shared
        let view = NSTextView()
        session.attach(view)
        return view
    }

    private func set(_ input: String, in view: NSTextView, session: TaskPaperSession) {
        view.string = input
        session.textDidChange(Notification(name: NSText.didChangeNotification, object: view))
    }

    @Test func conversionRequiresExplicitActionAndCopyNeverUsesStaleOutput() async throws {
        let session = TaskPaperSession()
        let view = editor(session)
        #expect(session.input.isEmpty && session.convert() == nil)
        set(Example.markdown, in: view, session: session)
        #expect(session.preview == nil && !session.busy)
        let job = try #require(session.convert())
        #expect(session.busy && session.convert() == nil)
        await job.value
        #expect(session.preview?.output == Example.taskPaper && session.preview?.rows == 2)
        var writes = [String]()
        session.copy { _ in false }
        #expect(!session.copied && session.issue == TaskPaperSheet.UI.copyFailed)
        session.copy { writes.append($0); return true }
        #expect(session.copied && session.issue == nil && writes == [Example.taskPaper])
        session.select(.taskPaper)
        #expect(session.target == .markdown && session.preview == nil && !session.copied)
        session.copy { writes.append($0); return true }
        set(Example.taskPaper, in: view, session: session)
        let reverse = try #require(session.convert())
        await reverse.value
        #expect(session.preview?.output == Example.markdown)
        // A native edit may arrive just before its notification.
        view.string = Example.initial
        session.copy { writes.append($0); return true }
        #expect(writes == [Example.taskPaper] && session.preview == nil)
    }

    @Test func replacementAndCancellationDiscardPendingResults() async throws {
        let session = TaskPaperSession()
        let view = editor(session)
        set(Example.markdown, in: view, session: session)
        let old = try #require(session.convert())
        set(Example.note, in: view, session: session)
        let fresh = try #require(session.convert())
        await fresh.value
        await old.value
        let result = try #require(session.preview)
        #expect(result.output.contains("@custom(value)") && result.rows == 1)
        #expect(result.warnings.contains { $0.contains("第 1 行") })
        #expect(result.warnings.contains { $0.contains("第 2 行") })
        let cancelled = try #require(session.convert())
        cancelled.cancel()
        await cancelled.value
        #expect(!session.busy && session.preview == nil && session.issue == nil)
        let closing = try #require(session.convert())
        session.invalidate()
        await closing.value
        #expect(session.preview == nil && !session.busy)
    }

    @Test func copyResultCannotOverwriteAnInterveningEditOrFormatChange() async throws {
        let session = TaskPaperSession()
        let view = editor(session)
        set(Example.markdown, in: view, session: session)
        let job = try #require(session.convert())
        await job.value
        try #require(session.preview != nil)
        session.copy { _ in
            self.set(Example.initial, in: view, session: session)
            return true
        }
        #expect(!session.copied && session.preview == nil && session.input == Example.initial)
        let changed = try #require(session.convert())
        await changed.value
        try #require(session.preview != nil)
        session.copy { _ in session.select(.taskPaper); return false }
        #expect(session.source == .taskPaper && session.issue == nil && !session.copied)
    }

    @Test func malformedInputReportsTheSourceLineWithoutPartialOutput() async throws {
        let session = TaskPaperSession()
        let view = editor(session)
        session.select(.taskPaper)
        set(Example.invalid, in: view, session: session)
        let task = try #require(session.convert())
        await task.value
        #expect(session.preview == nil && session.issue?.contains("第 2 行") == true)
        #expect(session.issue?.contains(Example.invalid) == false && session.input == Example.invalid)
        session.copy { _ in Issue.record("错误结果不得复制"); return false }
    }

    @Test func pasteIsBoundedByUTF8SizeAndValidSelectionBeforeInsertion() async throws {
        let session = TaskPaperSession()
        let view = editor(session)
        set(Example.initial, in: view, session: session)
        let task = try #require(session.convert())
        await task.value
        try #require(session.preview != nil)
        let full = NSRange(location: .zero, length: Example.initial.utf16.count)
        let boundary = String(repeating: "a", count: TaskPaperDocument.inputLimit)
        #expect(session.textView(view, shouldChangeTextIn: full, replacementString: boundary))
        #expect(!session.textView(view, shouldChangeTextIn: full, replacementString: boundary + "超"))
        #expect(session.input == Example.initial && session.preview == nil && session.issue == TaskPaperSheet.UI.limit)
        let split = (Example.initial as NSString).range(of: "𠮷")
        for range in [NSRange(location: split.location, length: 1),
                      NSRange(location: NSNotFound, length: .zero), NSRange(location: .zero, length: .max)] {
            #expect(!session.textView(view, shouldChangeTextIn: range, replacementString: "a"))
            #expect(!session.textView(view, shouldChangeTextIn: range, replacementString: nil))
        }
        set(boundary + "超", in: view, session: session)
        #expect(session.input == Example.initial && view.string == Example.initial)
    }

    @Test func nativePanesHaveStableLightDarkAndNarrowSizes() async throws {
        typealias UI = TaskPaperSheet.UI
        for (scheme, width) in [(ColorScheme.light, UI.compactWidth), (ColorScheme.dark, UI.width)] {
            let session = TaskPaperSession()
            let view = editor(session)
            set(Example.note, in: view, session: session)
            let job = try #require(session.convert())
            await job.value
            try #require(session.preview != nil)
            let sheet = TaskPaperSheet(session: session).environment(\.colorScheme, scheme).frame(width: width)
            let host = NSHostingView(rootView: sheet)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width == width && host.fittingSize.height == UI.height)
        }
    }
}
