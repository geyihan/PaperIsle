import AppKit
import Foundation
import Testing
@testable import PaperIsle

@MainActor
@Suite("专注随手记与会话恢复")
struct FocusJotSessionTests {
    private enum Sample {
        static let title = "示例任务", next = "另一任务"
        static let saved = "先前的任务备注", note = "尚未提交的进度备注"
        static let selected = "仅新增文字", marked = "pinyin"
        static let text = selected + "\r\n核对范围", later = "新的独立编辑", other = "另一个窗口"
        static let seconds = FocusTimerMath.secondsPerMinute
        static let broken = Data("invalid".utf8)
        static let remote = "ordinary"
        static let poll = Duration.milliseconds(20), timeout = Duration.seconds(5)
    }

    private func isolated(_ body: (Workspace, FocusSessionState, FocusJotStore) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        var item = PlanItem(title: Sample.title)
        item.note = Sample.saved
        try model.plans.save(item, replacing: nil)
        let task = try #require(model.plans.items.first)
        model.startFocusSession(task, returnFilter: .init(scope: .day))
        let session = try #require(model.focusSession)
        let store = FocusJotStore(home: home, taskID: session.taskID, reviewIdentity: session.reviewIdentity)
        try body(model, session, store)
    }

    @Test("冲突保留双方，阻止切换、退出和直接结束，明确放弃仅丢弃未保存的编辑")
    func pendingConflict() throws {
        try isolated { model, session, store in
            let draft = try FocusJotDraft(home: store.home, session: session)
            session.jot = draft
            let version = model.plans.generation
            try draft.edit(Sample.text)
            let current = try #require(try store.load())
            _ = try store.save(Sample.other, replacing: current)
            #expect(throws: (any Error).self) { try draft.edit(Sample.later) }
            #expect(draft.pending && draft.text == Sample.later)
            #expect(!session.hasPendingDraft)
            #expect(!model.stageFocusExit())
            #expect(!model.allowFocusSwitch(session))
            let next = PlanItem(title: Sample.next)
            try model.plans.save(next, replacing: nil)
            model.startFocusSession(next, returnFilter: .init(scope: .day))
            #expect(model.focusSession === session)
            model.endFocusSession(reopenPlanner: false)
            #expect(model.focusSession === session)
            #expect(session.jot?.text == Sample.later)
            #expect(try store.load()?.text == Sample.other)
            try draft.discard(draft.discardRequest, in: model, version: version)
            #expect(!draft.pending)
            #expect(try store.load()?.text == Sample.other)
            model.startFocusSession(next, returnFilter: .init(scope: .day))
            #expect(model.focusSession?.taskID == next.id)
            #expect(try FocusResume.take(home: store.home) == nil)
        }
    }

    @Test("未通知退出时可重新读稿，旧版备注和暂停计时仍按原格式恢复")
    func independentRecovery() throws {
        try isolated { model, session, store in
            session.noteDraft = Sample.note
            session.elapsedSeconds = Sample.seconds
            let old = session.checkpoint()
            let draft = try FocusJotDraft(home: store.home, session: session)
            session.jot = draft
            #expect(draft.text.isEmpty)
            try draft.edit(Sample.text)
            let relaunched = try FocusJotDraft(home: store.home, session: session)
            #expect(relaunched.text.utf8.elementsEqual(Sample.text.utf8))
            #expect(session.checkpoint() == old)
            #expect(model.stageFocusExit())
            let restarted = Workspace(files: model.files)
            restarted.resumeFocusIfNeeded()
            let resumed = try #require(restarted.focusSession)
            #expect(resumed.noteDraft == Sample.note && !resumed.running)
            #expect(resumed.pendingSeconds == Sample.seconds)
            let reopened = try FocusJotDraft(home: store.home, session: resumed)
            resumed.jot = reopened
            #expect(reopened.text == Sample.text)
            try reopened.discard(reopened.discardRequest, in: restarted, version: restarted.plans.generation)
            #expect(try store.load() == nil)
            #expect(resumed.checkpoint() == old)
            #expect(restarted.plans.items.first?.note == Sample.saved)
            #expect(restarted.plans.items.first?.actualMinutes == nil)
        }
    }

    @Test("原稿与预览逐字节核对，修改后再改回也不能复用旧确认")
    func frozenPreview() throws {
        try isolated { model, session, store in
            let draft = try FocusJotDraft(home: store.home, session: session)
            session.jot = draft
            let version = model.plans.generation
            try draft.edit(Sample.text)
            let discard = draft.discardRequest
            try draft.edit(Sample.later)
            #expect(throws: (any Error).self) { try draft.discard(discard, in: model, version: version) }
            let request = try draft.beginPreview(selectedOnly: false)
            #expect(request.text == Sample.later)
            let proof = try draft.sendProof(request.text)
            #expect(throws: (any Error).self) { try draft.checkSend(Sample.other) }
            #expect(throws: (any Error).self) { try draft.edit(Sample.other) }
            let first = try #require(try store.load())
            let second = try store.save(Sample.other, replacing: first)
            _ = try store.save(Sample.later, replacing: second)
            #expect(throws: (any Error).self) { try proof.checkDisk() }
            #expect(throws: (any Error).self) { try draft.checkSend(request.text) }
            draft.endPreview()
            #expect(throws: (any Error).self) {
                try draft.discard(draft.discardRequest, in: model, version: version)
            }
            #expect(try store.load()?.text == Sample.later)
        }
    }

    @Test("另一窗口恢复原任务后，救援窗口不能按旧确认舍弃草稿")
    func rescueDiscardAfterRestoration() throws {
        try isolated { model, _, _ in
            let row = OmniPlanRecord(id: Sample.remote, title: Sample.title, project: nil, tags: [],
                                     planned: nil, due: nil, completed: nil, status: .open)
            try model.plans.merge([row], links: [])
            let task = try #require(model.plans.items.first { $0.remoteID == Sample.remote })
            model.startFocusSession(task, returnFilter: .init(scope: .day))
            let session = try #require(model.focusSession)
            let home = model.files.home
            let store = FocusJotStore(home: home, taskID: task.id, reviewIdentity: task.reviewIdentity)
            let draft = try FocusJotDraft(home: home, session: session)
            session.jot = draft
            try draft.edit(Sample.text)
            let saved = try #require(try store.load())
            try model.plans.merge([], links: [])
            #expect(session.liveTask(in: model.plans) == nil)
            let version = model.plans.generation, request = draft.discardRequest
            try PlanStore(home: home).merge([row], links: [])
            #expect(throws: (any Error).self) {
                try draft.discard(request, in: model, version: version, orphaned: true)
            }
            model.plans.reload()
            #expect(session.liveTask(in: model.plans)?.id == task.id)
            #expect(throws: (any Error).self) {
                try draft.discard(request, in: model, version: model.plans.generation, orphaned: true)
            }
            #expect(try store.load() == saved)
            #expect(draft.text == Sample.text)
            try model.plans.merge([], links: [])
            try draft.discard(draft.discardRequest, in: model, version: model.plans.generation, orphaned: true)
            #expect(try store.load() == nil)
        }
    }

    @Test("连续键入先保存首笔，预览、关闭和正常退出立即保存合并后的文字")
    func nativeSaveBoundaries() throws {
        _ = NSApplication.shared
        try isolated { model, session, store in
            let draft = try FocusJotDraft(home: store.home, session: session)
            session.jot = draft
            let view = FocusJotTextView(frame: .zero)
            draft.attach(view)
            let changed = Notification(name: NSText.didChangeNotification, object: view)
            for value in [Sample.text, Sample.selected, Sample.later] {
                view.string = value
                draft.textDidChange(changed)
            }
            #expect(try store.load()?.text == Sample.text)
            #expect(draft.saving && !draft.needsRetry)
            let preview = try draft.beginPreview(selectedOnly: false)
            #expect(preview.text == Sample.later && !draft.pending)
            #expect(try store.load()?.text == Sample.later)
            draft.endPreview()
            for value in [Sample.text, Sample.selected] {
                view.string = value
                draft.textDidChange(changed)
            }
            #expect(draft.saving)
            try draft.prepareToLeave()
            #expect(try store.load()?.text == Sample.selected)
            for value in [Sample.text, Sample.other] {
                view.string = value
                draft.textDidChange(changed)
            }
            #expect(draft.saving)
            #expect(model.stageFocusExit())
            #expect(!draft.pending)
            #expect(try store.load()?.text == Sample.other)
            #expect(try FocusResume.take(home: store.home) == nil)
        }
    }

    @Test("连续输入停止后自动落盘，无需关窗或退出即可恢复")
    func nativeBackgroundRecovery() async throws {
        _ = NSApplication.shared
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let session = FocusSessionState(item: PlanItem(title: Sample.title), returnFilter: .init(scope: .day))
        let draft = try FocusJotDraft(home: home, session: session)
        let view = FocusJotTextView(frame: .zero)
        draft.attach(view)
        for value in [Sample.selected, Sample.other, Sample.text] {
            view.string = value
            draft.textDidChange(.init(name: NSText.didChangeNotification, object: view))
        }
        #expect(draft.saving)
        let deadline = ContinuousClock.now.advanced(by: Sample.timeout)
        while draft.saving && ContinuousClock.now < deadline { try await Task.sleep(for: Sample.poll) }
        #expect(!draft.pending)
        let recovered = try FocusJotDraft(home: home, session: session)
        #expect(recovered.text.utf8.elementsEqual(Sample.text.utf8))
    }

    @Test("合并键入期间出现并发写入，预览及退出均不得覆盖磁盘上的新稿")
    func nativeConflict() throws {
        _ = NSApplication.shared
        try isolated { model, session, store in
            let draft = try FocusJotDraft(home: store.home, session: session)
            session.jot = draft
            let view = FocusJotTextView(frame: .zero)
            draft.attach(view)
            for value in [Sample.text, Sample.later] {
                view.string = value
                draft.textDidChange(.init(name: NSText.didChangeNotification, object: view))
            }
            let first = try #require(try store.load())
            let elsewhere = try store.save(Sample.other, replacing: first)
            #expect(throws: (any Error).self) { try draft.beginPreview(selectedOnly: false) }
            #expect(!model.stageFocusExit())
            #expect(draft.needsRetry && draft.text == Sample.later && draft.preview == nil)
            #expect(try store.load() == elsewhere)
        }
    }

    @Test("输入法组词和选区变化不会触发全文发送")
    func nativeSelection() throws {
        _ = NSApplication.shared
        try isolated { _, session, store in
            let draft = try FocusJotDraft(home: store.home, session: session)
            try draft.edit(Sample.text)
            let view = FocusJotTextView(frame: .zero)
            draft.attach(view)
            let range = (Sample.text as NSString).range(of: Sample.selected)
            view.setSelectedRange(range)
            draft.textViewDidChangeSelection(.init(name: NSTextView.didChangeSelectionNotification, object: view))
            let request = try draft.beginPreview(selectedOnly: true)
            #expect(request.text == (Sample.text as NSString).substring(with: range))
            try draft.checkSend(request.text)
            draft.endPreview()
            #expect(throws: (any Error).self) { try draft.checkSend(request.text) }
            view.setSelectedRange(.init(location: .zero, length: .zero))
            #expect(throws: (any Error).self) { try draft.beginPreview(selectedOnly: true) }
            view.setMarkedText(Sample.marked,
                               selectedRange: .init(location: Sample.marked.utf16.count, length: .zero),
                               replacementRange: view.selectedRange())
            #expect(throws: (any Error).self) { try draft.beginPreview(selectedOnly: false) }
            #expect(throws: (any Error).self) { try draft.prepareToLeave() }
            #expect(try store.load()?.text == Sample.text)
            view.unmarkText()
            #expect(try store.load()?.text == view.string)
        }
    }

    @Test("损坏归档不能被打开、覆盖或以新草稿替代")
    func damagedArchive() throws {
        try isolated { _, session, store in
            let file = store.home.appending(path: store.recordID.uuidString + FocusJotPolicy.file)
            try Sample.broken.write(to: file)
            #expect(throws: (any Error).self) { try FocusJotDraft(home: store.home, session: session) }
            #expect(throws: (any Error).self) { try store.save(Sample.text, replacing: nil) }
            #expect(try Data(contentsOf: file) == Sample.broken)
        }
    }
}
