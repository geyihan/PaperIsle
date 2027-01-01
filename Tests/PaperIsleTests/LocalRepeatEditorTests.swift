import SwiftUI
import Foundation
import Testing
import IsleCore
@testable import PaperIsle

@Suite("重复编辑器的草稿规则")
struct LocalRepeatEditorTests {
    private typealias Edit = LocalRepeatEditing
    private enum Sample {
        static let day = PlanPolicy.calendar.startOfDay(for: .now)
        static let title = "整理待归档文件"
        static let note = "保留刚输入的内容"
        static let spacing = 3, occurrence = 2
    }

    @Test("修改间隔、切换按月及停止后恢复规则均不改变系列标识和期次")
    func changeRule() throws {
        var item = PlanItem(title: Sample.title, planned: Sample.day)
        Edit.choose(.monthly, in: &item, original: nil)
        #expect(item.localRepeat?.seriesID == item.id)
        #expect(item.localRepeat?.anchorDay == PlanPolicy.calendar.component(.day, from: Sample.day))
        item.localRepeat = LocalRepeat(seriesID: UUID(), occurrence: Sample.occurrence, frequency: .monthly,
                                       interval: Sample.spacing, anchorDay: LocalRepeat.anchorDayRange.upperBound)
        let original = item
        Edit.choose(.weekdays, in: &item, original: original)
        #expect(item.localRepeat?.seriesID == original.localRepeat?.seriesID)
        #expect(item.localRepeat?.occurrence == Sample.occurrence)
        #expect(item.localRepeat?.interval == LocalRepeat.intervalRange.lowerBound && item.localRepeat?.anchorDay == nil)
        try item.validate()
        Edit.choose(nil, in: &item, original: original)
        #expect(item.localRepeat == nil)
        Edit.choose(.monthly, in: &item, original: original)
        #expect(item == original)
    }

    @Test("明确跳过和撤销保留其他输入，改期或改规则后须先保存")
    func skip() throws {
        var item = PlanItem(title: Sample.title, status: .doing, planned: Sample.day)
        Edit.choose(.daily, in: &item, original: nil)
        let original = item
        item.note = Sample.note
        Edit.toggleSkip(&item, original: original)
        #expect(item.status == .cancelled && item.localRepeat?.skipped == true)
        try item.validate()
        Edit.toggleSkip(&item, original: original)
        #expect(item.status == .doing && item.localRepeat == original.localRepeat && item.note == Sample.note)
        item.plannedClock = PlanClock(hour: .zero, minute: .zero)
        #expect(!Edit.canSkip(item, original: original))
        item.plannedClock = nil
        Edit.choose(.weekly, in: &item, original: original)
        #expect(!Edit.canSkip(item, original: original))
        Edit.toggleSkip(&item, original: original)
        #expect(item.isUnfinished)
    }

    @Test("仅独立本机任务可设置，历史期不接受规则变更")
    func conditions() throws {
        var item = PlanItem(title: Sample.title)
        #expect(!Edit.available(item, original: nil, hasFamily: false))
        item.planned = Sample.day
        #expect(!Edit.available(item, original: nil, hasFamily: true))
        item.origin = .omniFocus
        #expect(!Edit.available(item, original: nil, hasFamily: false))
        item.origin = .local
        Edit.choose(.weekly, in: &item, original: nil)
        let history = try PlanWorkflow.updating(item, status: .done)
        var edited = history
        Edit.choose(nil, in: &edited, original: history)
        Edit.toggleSkip(&edited, original: history)
        #expect(edited == history)
    }
}

@Suite("本机重复的编辑入口")
struct LocalRepeatFormTests {
    private enum Sample {
        static let title = "整理本周资料", note = "仍需核对", changed = "暂缓核对"
        static let day = PlanPolicy.calendar.startOfDay(for: .now)
    }

    @MainActor @Test("侧栏修改和停止重复均计入草稿，取消修改恢复原始状态")
    func inspectorDraft() throws {
        var saved = PlanItem(title: Sample.title, planned: Sample.day, note: Sample.note)
        saved.localRepeat = LocalRepeat(seriesID: saved.id, frequency: .daily)
        let draft = PlanTaskInspectorDraft(saved, version: UUID())
        #expect(!draft.dirty)
        draft.form.item.localRepeat?.frequency = .weekly
        #expect(draft.dirty)
        #expect(try draft.form.checked().localRepeat?.frequency == .weekly)
        draft.form.item.localRepeat = nil
        #expect(draft.dirty)
        draft.form.item.localRepeat = saved.localRepeat
        #expect(!draft.dirty)
        draft.form.item.note = Sample.changed
        #expect(draft.dirty && draft.original.note == Sample.note)
    }

    @Test("新建时先保存本机重复，历史状态锁定，尚未保存的完成可撤销")
    func statusEditing() throws {
        var item = PlanItem(title: Sample.title, planned: Sample.day)
        let single = item
        item.localRepeat = LocalRepeat(seriesID: item.id, frequency: .daily)
        var form = PlanForm(item, choices: [])
        #expect(form.repeatStatusLocked(since: nil))
        #expect(!form.repeatStatusLocked(since: single))
        form.item = try PlanWorkflow.updating(item, status: .done)
        #expect(!form.repeatStatusLocked(since: item))
        #expect(form.repeatStatusLocked(since: form.item))
        form.item = try PlanWorkflow.updating(item, status: .cancelled)
        form.item.localRepeat?.skipped = true
        #expect(form.repeatStatusLocked(since: item))
    }

    @Test("本机重复规则不会随创建草稿切换到 OmniFocus")
    func destinationChange() throws {
        let input = PlanCreationRequest(version: UUID(), day: Sample.day)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [], parents: [:],
                                  tags: [], plannedDates: [:], displayOnly: [])
        var draft = try input.resolve(items: [], preferences: .init(), catalog: catalog, enabled: true)
        let remote = try #require(draft.omni)
        var form = draft.local
        form.item.title = Sample.title
        form.item.localRepeat = LocalRepeat(seriesID: form.item.id, frequency: .weekdays)
        #expect(throws: Problem.self) { try draft.switchToOmni(form) }
        #expect(!draft.useOmni && draft.omni?.values == remote.values)
        form.item.localRepeat = nil
        try draft.switchToOmni(form)
        #expect(draft.useOmni && draft.omni?.values.title == Sample.title)
    }

    @MainActor @Test("重复面板在侧栏宽度内完成排版，预览不改草稿或已保存的规则")
    func inspectorWidth() throws {
        let width = PlanTaskInspector.width - MistLayout.toolbarInset - MistLayout.toolbarInset
        for frequency in LocalRepeat.Frequency.allCases {
            var task = PlanItem(title: Sample.title, planned: Sample.day)
            let anchor = frequency == .monthly ? PlanPolicy.calendar.component(.day, from: Sample.day) : nil
            task.localRepeat = LocalRepeat(seriesID: task.id, frequency: frequency, anchorDay: anchor)
            let draft = PlanTaskInspectorDraft(task, version: UUID())
            let binding = Binding(get: { draft.form.item }, set: { draft.form.item = $0 })
            let view = LocalRepeatEditor(item: binding, original: task, hasFamily: false)
            let renderer = ImageRenderer(content: view)
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            var measured: CGSize?
            renderer.render { size, _ in measured = size }
            let size = try #require(measured)
            #expect(size.width <= width && size.height > .zero)
            #expect(!draft.dirty && draft.original == task)
        }
    }
}
