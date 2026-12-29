import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@MainActor
struct PlanTaskInspectorTests {
    private enum Fixture {
        static let anchor = Date(timeIntervalSince1970: 1_800_000_000)
        static let day = PlanPolicy.calendar.startOfDay(for: anchor)
        static let tomorrow = 1
        static let local = "阅读笔记"
        static let other = "整理材料"
        static let title = "阅读与练习"
        static let project = "自主学习"
        static let tag = "阅读"
        static let reason = "调整学习时间"
        static let remote = "inspector-test"
        static let slot = PlanClock(hour: 14, minute: 20)
        static let afterDeadline = PlanClock(hour: 14, minute: 21)
    }

    @Test("侧栏只在实际占用变化后检查重叠，移除估时后按默认时长提示")
    func checkEditedTime() throws {
        let version = UUID(), settings = PlanCapacitySettings()
        let original = PlanItem(title: Fixture.local, planned: Fixture.day, plannedClock: Fixture.slot,
                                estimatedMinutes: PlanClock.minutesPerHour)
        let other = PlanItem(title: Fixture.other, planned: Fixture.day, plannedClock: Fixture.slot)
        func preview(_ item: PlanItem) -> InspectorTimeChange? {
            InspectorTimeChange(original: original, proposed: item, version: version,
                                omniEnabled: false, settings: settings)
        }
        var draft = original
        draft.note = Fixture.reason
        #expect(preview(draft) == nil)
        draft.estimatedMinutes = nil
        let change = try #require(preview(draft))
        let proposal = change.proposal(original)
        #expect(proposal.targetEstimatedMinutes == settings.defaultBlockMinutes)
        let warning = try PlannerTimeConflicts.notice(for: proposal, items: [original, other], preferences: .init(),
                                                     catalog: nil, dependencies: [], omniEnabled: false)
        #expect(warning != nil && proposal.item == original && proposal.version == version)
        draft.plannedClock = nil
        #expect(preview(draft) == nil)
    }

    @Test("切换与关闭保留草稿，确认切换后过期按钮不能影响新选择")
    func switching() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let state = PlanTaskInspectorState()
            let first = PlanItem(title: Fixture.local), second = PlanItem(title: Fixture.other)
            try model.plans.save(first, replacing: nil)
            try model.plans.save(second, replacing: nil)
            state.open(first, model: model)
            let draft = try #require(state.draft)
            draft.form.tags = Fixture.tag
            #expect(state.dirty)
            state.open(first, model: model)
            #expect(state.pending == nil && state.draft === draft)
            state.close()
            let closing = try #require(state.pending)
            #expect(closing.destination == nil && state.item == first)
            state.cancel(closing)
            state.discard(closing, model: model)
            #expect(state.draft === draft && state.dirty)
            state.open(second, model: model)
            let switching = try #require(state.pending)
            state.cancel(closing)
            state.discard(closing, model: model)
            #expect(state.pending?.id == switching.id && state.draft === draft)
            #expect(switching.destination == second && draft.form.tags == Fixture.tag)
            state.discard(switching, model: model)
            #expect(state.item == second && !state.dirty)
            state.discard(closing, model: model)
            draft.form.item.note = Fixture.reason
            #expect(throws: Problem.self) { try state.save(draft, model: model) }
            #expect(state.item == second && !state.dirty && model.plans.items.contains(first))
            let replacement = try #require(state.draft)
            replacement.form.item.title = Fixture.title
            replacement.form.item.title = Fixture.other
            #expect(!state.dirty)
            state.close()
            #expect(state.item == nil)
        }
    }

    @Test("实际用时和分段编辑期间保留表单，关闭后再读更新，过期关闭不能影响新表单")
    func protectChildEditors() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let state = PlanTaskInspectorState()
            let item = PlanItem(title: Fixture.local), other = PlanItem(title: Fixture.other)
            try model.plans.save(item, replacing: nil)
            try model.plans.save(other, replacing: nil)
            state.open(item, model: model)
            let owner = try #require(state.draft)
            let log = WorkLogRequest(item)
            state.present(.workLog(WorkLogRequest(other)))
            #expect(!state.protectsInput)
            state.present(.workLog(log))
            state.open(other, model: model)
            state.close()
            state.reset()
            #expect(state.protectsInput && !state.dirty && state.child?.id == log.id)
            state.dismissChild(log.id, model: model)
            #expect(!state.protectsInput && state.draft === owner)
            let parts = try PlanPartsEditorDraft(item, version: model.plans.generation,
                                                 settings: model.plans.preferences.effectiveCapacity)
            state.present(.parts(parts, nil))
            state.dismissChild(log.id, model: model)
            var updated = item
            updated.note = Fixture.reason
            try model.plans.save(updated, replacing: item)
            state.refresh(model: model)
            #expect(state.child?.id == parts.id && state.draft === owner && state.item == item)
            state.dismissChild(parts.id, model: model)
            #expect(!state.protectsInput && state.item == updated && state.draft !== owner)
            #expect(model.plans.items.count == [item, other].count)
        }
    }

    @Test("保存时按日期和截止校验，返回含原计划日、改期历史和完成时间的正式记录")
    func validatedCommit() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let state = PlanTaskInspectorState()
            let next = try #require(PlanPolicy.calendar.date(byAdding: .day, value: Fixture.tomorrow, to: Fixture.day))
            let seed = PlanItem(title: Fixture.local, planned: Fixture.day, due: Fixture.day)
            try model.plans.save(seed, replacing: nil)
            state.open(seed, model: model)
            let draft = try #require(state.draft)
            draft.form.item.title = Fixture.title
            draft.setDay(next)
            draft.form.item.plannedClock = Fixture.slot
            draft.form.item.estimatedMinutes = PlanCapacitySettings.defaultBlock
            draft.form.item = try PlanWorkflow.updating(draft.form.item, status: .done)
            await draft.loadDirectory(.init(model), model: model)
            draft.form.project = Fixture.project
            draft.form.tags = Fixture.tag
            #expect(draft.needsReason)
            #expect(throws: Problem.self) { try state.save(draft, model: model) }
            draft.form.reason = Fixture.reason
            #expect(throws: Problem.self) { try state.save(draft, model: model) }
            #expect(state.dirty && state.draft === draft)
            draft.form.item.due = nil
            let saved = try state.save(draft, model: model)
            #expect(state.item == nil && !state.dirty)
            #expect(saved.title == Fixture.title && saved.original == Fixture.day && saved.planned == next)
            #expect(saved.moves.map(\.reason) == [Fixture.reason] && saved.plannedClock == Fixture.slot)
            #expect(saved.tags.map(\.name) == [Fixture.tag] && saved.project?.name == Fixture.project)
            #expect(saved.completed != nil && saved.estimatedMinutes == PlanCapacitySettings.defaultBlock)
            #expect(model.plans.items.contains(saved))
        }
    }

    @Test("其他视图更新时仅刷新干净草稿，禁止覆盖外部改动或跳到其他实例")
    func staleSelection() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let state = PlanTaskInspectorState()
            let first = PlanItem(title: Fixture.local)
            try model.plans.save(first, replacing: nil)
            state.open(first, model: model)
            var changed = first
            changed.title = Fixture.title
            try model.plans.save(changed, replacing: first)
            state.refresh(model: model)
            #expect(state.item == changed)
            let draft = try #require(state.draft)
            draft.form.item.note = Fixture.reason
            try model.plans.save(first, replacing: changed)
            state.refresh(model: model)
            #expect(throws: Problem.self) { try state.save(draft, model: model) }
            #expect(state.dirty && state.draft === draft && draft.form.item.note == Fixture.reason)
            #expect(model.plans.items.contains(first))
            state.open(first, model: model)
            let request = try #require(state.pending)
            try model.plans.remove(first)
            state.discard(request, model: model)
            #expect(state.draft === draft && state.dirty)
            state.close()
            let close = try #require(state.pending)
            state.discard(close, model: model)
            #expect(state.item == nil && !state.dirty)
        }
    }

    @Test("完整编辑按变更后上级核对精确截止，新建与侧栏共用同一校验")
    func fullEditorSchedule() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let limit = try #require(Fixture.slot.exactDate(on: Fixture.day))
            let parent = PlanItem(title: Fixture.project, due: limit)
            let task = PlanItem(title: Fixture.local, planned: Fixture.day, due: Fixture.day, plannedClock: Fixture.afterDeadline)
            try model.plans.save(parent, replacing: nil)
            let version = model.plans.generation
            var newTask = PlanForm(task, choices: [])
            newTask.item.due = limit
            #expect(throws: Problem.self) { try newTask.persist(in: model, replacing: nil, picked: [:]) }
            #expect(model.plans.generation == version)
            newTask.item.due = Fixture.day
            let saved = try newTask.persist(in: model, replacing: nil, picked: [:])
            var editing = PlanForm(saved, choices: [])
            editing.item.localParentID = parent.id
            #expect(throws: Problem.self) { try editing.persist(in: model, replacing: saved, picked: [:]) }
            #expect(model.plans.items.contains(saved))
            editing.item.plannedClock = Fixture.slot
            let linked = try editing.persist(in: model, replacing: saved, picked: [:])
            #expect(linked.localParentID == parent.id && linked.plannedClock == Fixture.slot)
        }
    }

    @Test("工作范围排除当前项目后不能覆盖计划，草稿保留至范围恢复")
    func scopeChangedDuringEdit() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let state = PlanTaskInspectorState()
            let project = try PlanFacet.local(Fixture.project)
            let task = PlanItem(title: Fixture.local, project: project)
            try model.plans.save(task, replacing: nil)
            state.open(task, model: model)
            let draft = try #require(state.draft)
            draft.form.item.note = Fixture.reason
            let previous = model.plans.preferences
            var restricted = previous
            restricted.workScope.excludedProjects = [project.id]
            try model.plans.configure(restricted)
            #expect(throws: Problem.self) { try state.save(draft, model: model) }
            #expect(state.draft === draft && state.dirty && model.plans.items.contains(task))
            try model.plans.configure(previous)
            let saved = try state.save(draft, model: model)
            #expect(saved.note == Fixture.reason && !state.dirty)
        }
    }

    @Test("编辑期间新增子任务，恢复原项目后可保存其他输入")
    func newChildLocksProject() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let state = PlanTaskInspectorState()
            let project = try PlanFacet.local(Fixture.project)
            let parent = PlanItem(title: Fixture.local, project: project)
            try model.plans.save(parent, replacing: nil)
            state.open(parent, model: model)
            let draft = try #require(state.draft)
            await draft.loadDirectory(.init(model), model: model)
            draft.form.item.note = Fixture.reason
            draft.form.item.project = try PlanFacet.local(Fixture.other)
            draft.form.project = Fixture.other
            let child = PlanItem(title: Fixture.title, project: project, localParentID: parent.id)
            try model.plans.save(child, replacing: nil)
            await draft.loadDirectory(.init(model), model: model)
            #expect(draft.family && draft.changedProject)
            #expect(throws: Problem.self) { try state.save(draft, model: model) }
            draft.restoreProject()
            #expect(!draft.changedProject && state.dirty)
            let saved = try state.save(draft, model: model)
            #expect(saved.project == project && saved.note == Fixture.reason)
            #expect(model.plans.items.contains(child))
        }
    }

    @Test("同一时间戳的多条改期记录均按逆序显示")
    func repeatedMoveTimestamp() {
        let removed = PlanMove(from: Fixture.day, to: nil, reason: Fixture.reason, at: Fixture.anchor)
        let restored = PlanMove(from: nil, to: Fixture.day, reason: Fixture.other, at: Fixture.anchor)
        let item = PlanItem(title: Fixture.local, planned: Fixture.day, original: Fixture.day, moves: [removed, restored])
        let draft = PlanTaskInspectorDraft(item, version: UUID())
        let history = draft.historyPositions.map { draft.form.item.moves[$0] }
        #expect(history == [restored, removed])
    }

    @Test("外部任务拒绝直接改写标题，本机排期和备注可以独立保存")
    func remoteFields() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let state = PlanTaskInspectorState()
            let source = OmniPlanRecord(id: Fixture.remote, title: Fixture.local, project: nil, tags: [],
                                        planned: nil, due: nil, completed: nil, status: .open)
            try model.plans.merge([source], links: [])
            let remote = try #require(model.plans.items.first { $0.remoteID == Fixture.remote })
            state.open(remote, model: model)
            let draft = try #require(state.draft)
            draft.form.item.title = Fixture.title
            #expect(throws: Problem.self) { try state.save(draft, model: model) }
            draft.form.item.title = Fixture.local
            try #require(!model.omniEnabled)
            draft.form.item.materials = [TaskMaterial(key: .init(library: UUID(), document: UUID()), anchor: nil)]
            #expect(throws: Problem.self) { try state.save(draft, model: model) }
            #expect(state.dirty && model.plans.items.contains(remote))
            draft.form.item.materials = nil
            draft.setDay(Fixture.day)
            draft.form.item.note = Fixture.reason
            let saved = try state.save(draft, model: model)
            #expect(saved.title == source.title && saved.note == Fixture.reason)
            #expect(saved.planned == Fixture.day && saved.remotePlan == nil && saved.moves.isEmpty)
        }
    }
}
