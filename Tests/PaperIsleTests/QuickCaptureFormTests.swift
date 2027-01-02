import AppKit
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("全局快速捕获的输入、预览与保存")
struct QuickCaptureFormTests {
    private enum Sample {
        static let first = "待整理"
        static let later = "后来补写"
        static let clip = "第一行\n第二行"
        static let appended = first + "\n" + clip
        static let marked = "pinyin"
        static let invalid = "\u{1}"
        static let blanks = "  "
        static let task = "明天下午三点整理项目资料 30分钟"
        static let title = "整理项目资料"
        static let clockOnly = "下午三点整理项目资料"
        static let calendarID = "local-test-calendar"
        static let composed = "café", decomposed = "cafe\u{301}"
        static let tooLarge = String(repeating: "字", count: Policy.maxNote + 1)
        static let one = 1
    }

    @Test("隐私剪贴板在读取正文前拒绝，后续普通复制仍可追加")
    func concealedPasteboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let draft = QuickCaptureDraft()
        draft.text = Sample.first
        let clipboard = MCPPrivateClipboard(board: board)
        defer { clipboard.clear() }
        try clipboard.copy(Sample.later)
        var reads = Int.zero
        draft.importText(from: board) { _ in reads += Sample.one; return Sample.clip }
        #expect(reads == .zero && draft.text == Sample.first && draft.issue != nil)

        let first = NSPasteboardItem(), protected = NSPasteboardItem()
        try #require(first.setString(Sample.clip, forType: .string))
        try #require(protected.setData(Data(), forType: MCPPrivateClipboard.concealedType))
        try #require(protected.setString(Sample.later, forType: .string))
        board.clearContents()
        try #require(board.writeObjects([first, protected]))
        draft.importText(from: board) { _ in reads += Sample.one; return Sample.clip }
        #expect(reads == .zero && draft.text == Sample.first && draft.issue != nil)

        board.clearContents()
        try #require(board.setString(Sample.clip, forType: .string))
        draft.importText(from: board)
        #expect(draft.text == Sample.appended && draft.issue == nil)
    }

    @Test("剪贴板提供者换代时不追加任一版本，也不清除新的剪贴板内容")
    func replacementDuringRead() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        try #require(board.setString(Sample.clip, forType: .string))
        let draft = QuickCaptureDraft()
        draft.text = Sample.first
        draft.importText(from: board) { source in
            let original = source.string(forType: .string)
            source.clearContents()
            source.setString(Sample.later, forType: .string)
            return original
        }
        #expect(draft.text == Sample.first && draft.issue != nil && draft.canSave)
        #expect(board.string(forType: .string) == Sample.later)
    }

    @Test("无项目的本机定时任务仅在默认日历自动写入可用时提示")
    func calendarNotice() {
        var settings = CalendarSyncConfig()
        let normal = QuickCaptureForm.taskDestination(for: settings)
        settings.enabled = true
        settings.automatic = true
        #expect(QuickCaptureForm.taskDestination(for: settings) == normal)
        settings.defaultCalendarID = Sample.calendarID
        #expect(QuickCaptureForm.taskDestination(for: settings) != normal)
        settings.origins = [.omniFocus]
        #expect(QuickCaptureForm.taskDestination(for: settings) == normal)
        settings.origins = [.local]
        settings.automatic = false
        #expect(QuickCaptureForm.taskDestination(for: settings) == normal)
        settings.automatic = true
        settings.enabled = false
        #expect(QuickCaptureForm.taskDestination(for: settings) == normal)
    }

    @Test("仅在请求时读取纯文本，追加而不覆盖，非法和迟到结果不改动已有输入")
    func explicitImport() {
        let draft = QuickCaptureDraft()
        #expect(!draft.hasInput && !draft.canSave)
        draft.text = Sample.first
        var reads = Int.zero
        draft.importText {
            reads += Sample.one
            return Sample.clip
        }
        #expect(reads == Sample.one && draft.text == Sample.appended && draft.canSave)
        for invalid in [nil, Sample.invalid, Sample.blanks, Sample.tooLarge] {
            draft.importText { invalid }
            #expect(draft.text == Sample.appended && draft.issue != nil)
        }
        draft.importText {
            draft.text = Sample.later
            return Sample.clip
        }
        #expect(draft.text == Sample.later && draft.issue != nil)
        var hidden = false
        draft.hide { hidden = true }
        #expect(hidden && draft.hasInput && draft.text == Sample.later)
    }

    @Test("先预览识别结果，取消排期保留完整任务标题；多行可切换为笔记")
    func preview() async throws {
        let draft = QuickCaptureDraft()
        draft.kind = .task
        draft.text = Sample.task
        #expect(draft.canSave && draft.titlePreview == Sample.title && draft.schedulePreview != nil)
        draft.applySuggestion = false
        var saved: QuickCaptureDraft.Submission?
        let pending = draft.submit(using: { saved = $0 }, onSaved: {})
        let task = try #require(pending)
        await task.value
        #expect(saved?.text == Sample.task && saved?.applySuggestion == false)
        #expect(!draft.hasInput && draft.titlePreview == nil && draft.schedulePreview == nil)
        draft.text = Sample.clip
        #expect(!draft.canSave && draft.issue != nil)
        draft.kind = .note
        #expect(draft.text == Sample.clip && draft.canSave && draft.issue == nil)
        draft.text = Sample.blanks
        #expect(!draft.canSave && draft.issue != nil)
    }

    @Test("只带时刻的任务也展示实际保存的日期")
    func clockOnly() async throws {
        let draft = QuickCaptureDraft()
        draft.kind = .task
        draft.text = Sample.clockOnly
        let preview = try #require(draft.schedulePreview)
        let task = draft.submit(using: { input in
            #expect(input.applySuggestion && input.preview?.plannedClock != nil)
            #expect(preview.contains(WeekPolicy.key(input.reference)))
        }, onSaved: {})
        let pending = try #require(task)
        await pending.value
        #expect(!draft.hasInput)
    }

    @Test("短横线数字候选默认关闭开关，变更需重新确认，不回退清晰日期默认与手动选择")
    func hyphenConfirmation() async throws {
        enum Ambiguous {
            static let task = "06-10 学习"
            static let edited = "06-10 学习 2"
            static let other = "06-11 整理"
            static let withClock = "06-10 下午三点 学习"
            static let cleaned = "学习"
            static let pure = "01-05"
        }
        let draft = QuickCaptureDraft()
        draft.kind = .task
        draft.text = Ambiguous.task
        #expect(!draft.applySuggestion && draft.titlePreview == Ambiguous.cleaned && draft.schedulePreview != nil)
        var unconfirmed: QuickCaptureDraft.Submission?
        let pendingFirst = draft.submit(using: { unconfirmed = $0 }, onSaved: {})
        let first = try #require(pendingFirst)
        await first.value
        #expect(unconfirmed?.text == Ambiguous.task && unconfirmed?.applySuggestion == false)

        draft.text = Ambiguous.other
        #expect(!draft.applySuggestion)
        draft.applySuggestion = true
        var confirmed: QuickCaptureDraft.Submission?
        let pendingSecond = draft.submit(using: { confirmed = $0 }, onSaved: {})
        let second = try #require(pendingSecond)
        await second.value
        #expect(confirmed?.text == Ambiguous.other && confirmed?.applySuggestion == true)

        draft.text = Ambiguous.task
        #expect(!draft.applySuggestion)
        draft.applySuggestion = true
        draft.text = Ambiguous.edited
        #expect(!draft.applySuggestion)
        draft.text = Ambiguous.withClock
        #expect(!draft.applySuggestion && draft.schedulePreview != nil)
        draft.applySuggestion = true
        draft.kind = .note
        draft.kind = .task
        #expect(!draft.applySuggestion)

        draft.text = Sample.task
        #expect(draft.applySuggestion && draft.titlePreview == Sample.title)
        draft.applySuggestion = false
        draft.text = Ambiguous.task
        #expect(!draft.applySuggestion)
        draft.applySuggestion = true
        draft.text = Sample.task
        #expect(!draft.applySuggestion)
        draft.text = Ambiguous.pure
        #expect(draft.canSave && draft.titlePreview == nil && draft.schedulePreview == nil)
    }

    @Test("保存只触发一次，期间不能读取剪贴板或隐藏，失败保留输入，重试成功才清空")
    func submitOnce() async throws {
        let draft = QuickCaptureDraft()
        draft.kind = .thought
        draft.text = Sample.first
        var reads = Int.zero, attempts = Int.zero, closed = Int.zero
        let failed = draft.submit(using: { _ in
            attempts += Sample.one
            throw PlanArchivePolicy.failed
        }, onSaved: { closed += Sample.one })
        let first = try #require(failed)
        #expect(draft.busy && !draft.canSave)
        let second = draft.submit(using: { _ in attempts += Sample.one }, onSaved: { closed += Sample.one })
        draft.hide { closed += Sample.one }
        draft.importText { reads += Sample.one; return Sample.clip }
        #expect(second == nil && reads == .zero && closed == .zero)
        await first.value
        #expect(!draft.busy && draft.text == Sample.first && draft.issue != nil && draft.canSave)
        #expect(attempts == Sample.one && closed == .zero)
        let retry = draft.submit(using: { input in
            #expect(input.kind == .thought && input.text == Sample.first && !input.applySuggestion)
        }, onSaved: { closed += Sample.one })
        let pending = try #require(retry)
        await pending.value
        #expect(!draft.hasInput && !draft.busy && draft.issue == nil && closed == Sample.one)
    }

    @Test("保存期间的 Unicode 等价新输入仍保留")
    func lateInput() async throws {
        let draft = QuickCaptureDraft()
        draft.text = Sample.composed
        var hidden = false
        let save = draft.submit(using: { input in
            #expect(input.text.utf8.elementsEqual(Sample.composed.utf8))
            draft.text = Sample.decomposed
        }, onSaved: { hidden = true })
        let pending = try #require(save)
        await pending.value
        #expect(!hidden && draft.issue != nil && draft.text.utf8.elementsEqual(Sample.decomposed.utf8))
    }

    @Test("组词时不提交、不隐藏、不粘贴，结束后保存实际文本")
    func markedText() {
        _ = NSApplication.shared
        let draft = QuickCaptureDraft()
        let editor = FocusJotTextView(frame: .zero)
        draft.text = Sample.first
        draft.attach(editor)
        editor.setMarkedText(Sample.marked,
                             selectedRange: .init(location: Sample.marked.utf16.count, length: .zero),
                             replacementRange: editor.selectedRange())
        var hidden = false, reads = Int.zero
        draft.hide { hidden = true }
        draft.importText { reads += Sample.one; return Sample.clip }
        let blocked = draft.submit(using: { _ in }, onSaved: { hidden = true })
        #expect(blocked == nil && !hidden && reads == .zero && draft.hasInput && draft.text == Sample.first)
        editor.unmarkText()
        #expect(draft.text.utf8.elementsEqual(editor.string.utf8) && draft.canSave)
        draft.hide { hidden = true }
        #expect(hidden)
    }

    @Test("隐藏面板自动聚焦，原生输入和追加粘贴可撤销，隐藏重开继续同一份草稿")
    func transientPanel() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let draft = QuickCaptureDraft()
            let controller = GlobalCapturePanel()
            defer { controller.dismiss() }
            @MainActor func attach() async throws -> FocusJotTextView {
                let window = controller.windowForPresentation(title: QuickCaptureForm.title,
                    size: QuickCaptureForm.panelSize, onCancel: { draft.hide { controller.dismiss() } }) {
                    QuickCaptureForm(model: model, draft: draft, close: controller.dismiss)
                }
                let panel = try #require(window)
                panel.contentView?.layoutSubtreeIfNeeded()
                // Focus is requested on the main queue as soon as the editor is mounted.
                await withCheckedContinuation { resume in
                    DispatchQueue.main.async { resume.resume() }
                }
                #expect(!panel.isVisible)
                return try #require(panel.firstResponder as? FocusJotTextView)
            }
            let editor = try await attach()
            let history = try #require(editor.undoManager)
            // Model two separate AppKit events without relying on a timer.
            history.groupsByEvent = false
            history.beginUndoGrouping()
            editor.insertText(Sample.first, replacementRange: editor.selectedRange())
            history.endUndoGrouping()
            #expect(history.canUndo)
            history.beginUndoGrouping()
            draft.importText { Sample.clip }
            history.endUndoGrouping()
            #expect(editor.string == Sample.appended && draft.text == Sample.appended)
            #expect(history.canUndo)
            history.undo()
            #expect(editor.string == Sample.first)
            #expect(draft.text == Sample.first)
            #expect(history.canRedo)
            history.redo()
            #expect(editor.string == Sample.appended)
            #expect(draft.text == Sample.appended)
            history.undo()
            controller.window?.performClose(nil)
            #expect(controller.window == nil && draft.hasInput)
            let next = try await attach()
            #expect(next !== editor && next.string == Sample.first)
            history.redo()
            #expect(draft.text == Sample.first && next.string == Sample.first)
            var saved: String?
            let pending = draft.submit(using: { saved = $0.text }, onSaved: controller.dismiss)
            let write = try #require(pending)
            await write.value
            #expect(saved == Sample.first && !draft.hasInput && controller.window == nil)
        }
    }
}
