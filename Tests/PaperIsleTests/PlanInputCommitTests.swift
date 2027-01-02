import Foundation
import IsleCore
import IslePlanning
import Testing
@testable import PaperIsle

@MainActor
@Suite("计划输入的异步提交与草稿保护")
struct PlanInputCommitTests {
    private enum Sample {
        static let task = "整理资料"
        static let other = "整理索引"
        static let note = "补充说明"
        static let composed = "café"
        static let decomposed = "cafe\u{301}"
        static let project = "阅读笔记"
        static let heading = "待校对"
        static let estimate = 30
        static let inline = "\(task) \(estimate)分钟"
    }

    @Test("侧栏保留迟到的等价字符输入，加载项目目录不打断保存")
    func lateInput() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let store = model.plans, state = PlanTaskInspectorState()
            let task = PlanItem(title: Sample.task, project: try .local(Sample.project))
            try store.save(task, replacing: nil)
            state.open(task, model: model)
            let draft = try #require(state.draft)
            draft.form.item.estimatedMinutes = Sample.estimate
            draft.form.item.note = Sample.composed
            let submitted = PlanForm.Submission(draft.form, picked: draft.picked, model: model)
            await draft.loadDirectory(.init(model), model: model)
            #expect(submitted.matches(draft.form, picked: draft.picked))
            let plan = store.reportHome.appending(path: PlanArchivePolicy.file)
            let before = try Data(contentsOf: plan), version = store.generation
            await #expect(throws: Problem.self) {
                try await state.saveFromUI(draft, submission: submitted, model: model) {
                    draft.form.item.note = Sample.decomposed
                }
            }
            #expect(!submitted.matches(draft.form, picked: draft.picked))
            #expect(state.draft === draft && state.dirty && store.generation == version)
            #expect(try Data(contentsOf: plan) == before)
            let retry = PlanForm.Submission(draft.form, picked: draft.picked, model: model)
            let saved = try await state.saveFromUI(draft, submission: retry, model: model) {}
            #expect(saved.note.utf8.elementsEqual(Sample.decomposed.utf8))
            #expect(saved.estimatedMinutes == Sample.estimate && state.draft == nil && !state.dirty)
            #expect(PlanStore(home: store.reportHome).items == [saved])
        }
    }

    @Test("侧栏更新曾关联目标任务并新建任务时不改写历史目标归档")
    func planSavesPreserveGoalArchive() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let store = model.plans, goals = model.goals, state = PlanTaskInspectorState()
            let task = PlanItem(title: Sample.task, project: try .local(Sample.project))
            try store.save(task, replacing: nil)
            let template = try goals.createTwelveWeekTemplateDraft()
            _ = try goals.linkTask(task, toGoal: template.starterGoal.id, isPrimary: true)
            let archive = store.reportHome.appending(path: GoalArchivePolicy.file)
            let beforeGoals = try Data(contentsOf: archive), goalVersion = goals.generation
            #expect(!beforeGoals.isEmpty)

            state.open(task, model: model)
            let draft = try #require(state.draft)
            draft.form.item.note = Sample.note
            let update = PlanForm.Submission(draft.form, picked: draft.picked, model: model)
            let updated = try await state.saveFromUI(draft, submission: update, model: model) {}
            #expect(updated.id == task.id && updated.note == Sample.note && state.draft == nil && !state.dirty)

            var form = PlanForm(PlanItem(title: Sample.other, project: try .local(Sample.project)), choices: store.items)
            form.item.estimatedMinutes = Sample.estimate
            let submitted = PlanForm.Submission(form, picked: [:], model: model)
            let created = try await submitted.persist(in: model, replacing: nil) {}

            let reloaded = PlanStore(home: store.reportHome).items
            #expect(reloaded.count == 2 && created.id != updated.id)
            let savedExisting = try #require(reloaded.first { $0.id == updated.id })
            let savedCreated = try #require(reloaded.first { $0.id == created.id })
            #expect(savedExisting == updated && savedExisting.note == Sample.note)
            #expect(savedCreated == created && savedCreated.title == Sample.other && savedCreated.estimatedMinutes == Sample.estimate)
            #expect(goals.generation == goalVersion)
            #expect(try Data(contentsOf: archive) == beforeGoals)
        }
    }

    @Test("待确认切换和过期提交均不能覆盖侧栏草稿或其他任务")
    func changedTargetAndVersion() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let store = model.plans, state = PlanTaskInspectorState()
            let task = PlanItem(title: Sample.task), other = PlanItem(title: Sample.other)
            try store.save(task, replacing: nil)
            try store.save(other, replacing: nil)
            state.open(task, model: model)
            let draft = try #require(state.draft)
            draft.form.item.note = Sample.note
            let submission = PlanForm.Submission(draft.form, picked: draft.picked, model: model)
            await #expect(throws: Problem.self) {
                try await state.saveFromUI(draft, submission: submission, model: model) {
                    state.open(other, model: model)
                }
            }
            let pending = try #require(state.pending)
            #expect(pending.destination == other && state.draft === draft && state.dirty)
            state.cancel(pending)
            let updated = try PlanWorkflow.updating(other, status: .done)
            try store.save(updated, replacing: other)
            await #expect(throws: Problem.self) {
                try await state.saveFromUI(draft, submission: submission, model: model) {}
            }
            #expect(state.draft === draft && draft.form.item.note == Sample.note)
            #expect(PlanStore(home: store.reportHome).items == [updated, task])
        }
    }

    @Test("新建表单提交前重新核对关联选择，变更时不创建任务")
    func changedCreationInput() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let store = model.plans, task = PlanItem(title: Sample.task)
            let form = PlanForm(task, choices: [])
            let submission = PlanForm.Submission(form, picked: [:], model: model)
            var note = Sample.note
            func prepare(_ item: PlanItem) -> PlanItem {
                var result = item
                result.note = note
                return result
            }
            await #expect(throws: Problem.self) {
                try await submission.persist(in: model, replacing: nil, prepare: prepare) {
                    note = Sample.other
                }
            }
            #expect(store.items.isEmpty && PlanStore(home: store.reportHome).items.isEmpty)
            let saved = try await submission.persist(in: model, replacing: nil, prepare: prepare) {}
            #expect(saved.id == task.id && saved.note == Sample.other)
            #expect(PlanStore(home: store.reportHome).items == [saved])
        }
    }

    @Test("行内新建按原始输入核对，提取时长后保留迟到的备注")
    func inlineInput() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let store = model.plans
            var typed = try InlineTaskDraft.prepare(.init(version: store.generation, day: nil),
                items: store.items, preferences: store.preferences, catalog: nil, enabled: false, pending: false)
            typed.title = Sample.inline
            let entry = InlineTaskEntry(typed)
            let proposed = try typed.submitting()
            #expect(proposed.title == Sample.task && proposed.estimatedMinutes == Sample.estimate)
            await #expect(throws: Problem.self) {
                try await proposed.saveLocalFromUI(store: store, enabled: false) {
                    entry.draft.note = Sample.note
                    guard typed.matchesLocalInput(entry.draft) else { throw PlanArchivePolicy.stale }
                }
            }
            #expect(store.items.isEmpty && entry.draft.title == Sample.inline)
            let current = entry.draft
            let saved = try await current.submitting().saveLocalFromUI(store: store, enabled: false) {
                guard current.matchesLocalInput(entry.draft) else { throw PlanArchivePolicy.stale }
            }
            #expect(saved.title == Sample.task && saved.note == Sample.note && saved.estimatedMinutes == Sample.estimate)
            #expect(PlanStore(home: store.reportHome).items == [saved])
        }
    }

    @Test("分节输入变更时不升级存档，草稿可重新提交")
    func headingInput() async throws {
        try await WorkspaceTestStartup.run(prepare: { _ in () }) { model, _ in
            let store = model.plans, item = PlanItem(title: Sample.task, project: try .local(Sample.project))
            try store.save(item, replacing: nil)
            let version = store.generation
            let backup = store.reportHome.appending(path: PlanHeadingUpgradeBackup.file)
            var title = Sample.heading
            let submission = ProjectHeadingEditor.Submission(edit: .create(title, member: item.reviewIdentity)) {
                title == Sample.heading
            }
            await #expect(throws: Problem.self) {
                try await store.editHeadingFromUI(submission.edit, for: item, version: version, omniEnabled: false) {
                    title = Sample.other
                    try submission.validate()
                }
            }
            #expect(store.generation == version && store.preferences.projectHeadings == nil)
            #expect(!FileManager.default.fileExists(atPath: backup.path))
            title = Sample.heading
            try await store.editHeadingFromUI(submission.edit, for: item, version: version, omniEnabled: false) {
                try submission.validate()
            }
            let reopened = PlanStore(home: store.reportHome)
            #expect(reopened.preferences.projectHeadings?.heading(for: item)?.title == Sample.heading)
        }
    }
}
