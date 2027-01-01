import AppKit
import IsleCore
import IsleStorage
import SwiftUI
import Testing
@testable import PaperIsle

@MainActor
@Suite("主页计划导航", .serialized)
struct PlannerHomeNavigationTests {
    private enum Sample {
        static let library = "练习册", title = "课程笔记", body = "第一节", revised = "第二节的草稿"
        static let task = "整理练习题"
    }

    private func isolated(_ run: (Workspace, Entry) async throws -> Void) async throws {
        try await WorkspaceTestStartup.run(prepare: { files in
            let book = try LibraryStore.create(at: files.myLibrary, name: Sample.library, hierarchical: true)
            let document = Document(title: Sample.title, body: Sample.body)
            let saved = try LibraryStore.save(document, in: book)
            var state = LocalState(examples: false)
            state.rememberBrowse(.library(saved.id), surface: .home)
            try state.save(to: files.settings)
            return document.id
        }) { model, id in
            let entry = try #require(model.folderArticles.first { $0.doc.id == id })
            defer { model.selection.search.cancel() }
            try await run(model, entry)
        }
    }

    @Test("主页切换共用计划快照，退出再进才重读其他窗口的修改")
    func sharedSnapshot() async throws {
        try await isolated { model, _ in
            let scope = model.scope
            let search = model.selection.search.generation
            model.openPlannerHome(.calendar)
            try #require(model.plannerHomeSection == .calendar && model.panel == nil)
            let generation = model.plans.generation
            // Reloading identical bytes would keep the generation unchanged.
            let task = PlanItem(title: Sample.task)
            try PlanStore(home: model.files.home).save(task, replacing: nil)
            for section: PlanCenter.Section in [.taskBoard, .quadrants, .today, .today] {
                model.openPlannerHome(section)
                #expect(model.plannerHomeSection == section && model.panel == nil)
                #expect(model.plans.generation == generation && model.plans.items.isEmpty)
            }
            model.showPlans()
            #expect(model.plannerHomeSection == .calendar && model.panel == nil)
            #expect(model.plans.generation == generation)
            #expect(model.closePlannerHome())
            #expect(model.plannerHomeSection == nil && model.panel == nil)
            #expect(model.scope == scope && model.selection.search.generation == search)
            model.openPlannerHome(.quadrants)
            #expect(model.plans.items.map(\.id) == [task.id])
            model.returnToLibrary()
            #expect(model.plannerHomeSection == nil && model.scope == scope)
        }
    }

    @Test("计划有未提交修改时不换页、不切目录、不再打开弹窗，结束编辑后目录可用")
    func protectPlanDraft() async throws {
        try await isolated { model, _ in
            let original = model.scope
            model.openPlannerHome(.taskBoard)
            try #require(model.plannerHomeSection == .taskBoard)
            model.editingPlan = true
            #expect(!model.closePlannerHome())
            model.openPlannerHome(.quadrants)
            model.showPlans()
            model.showPlans(seed: PlanItem(title: Sample.task))
            model.setScope(.saved)
            model.returnToLibrary()
            #expect(model.scope == original && model.panel == nil)
            #expect(model.editingPlan && model.plannerHomeSection == .taskBoard)
            model.editingPlan = false
            model.setScope(.saved)
            #expect(model.plannerHomeSection == nil && model.scope == .saved)
        }
    }

    @Test("主页表单阻止新建和恢复标签，解除锁定后仍能打开同一篇笔记")
    func protectEditorCommands() async throws {
        try await isolated { model, entry in
            model.edit(entry)
            model.closeEditor()
            model.openPlannerHome(.calendar)
            try #require(model.canReopenEditor && model.canStartDocument && model.showingPlannerHome)
            let destination = try #require(model.commandDestination.creation)
            model.editingPlan = true
            #expect(!model.canStartDocument && !model.canReopenEditor)
            model.newDocument()
            model.reopenEditor()
            #expect(model.editorTabs.isEmpty && model.plannerHomeSection == .calendar)
            model.editingPlan = false
            model.planner.homeDialog = true
            model.newDocument(at: destination, files: [])
            model.reopenEditor()
            #expect(model.editorTabs.isEmpty && model.plannerHomeSection == .calendar)
            model.planner.homeDialog = false
            try #require(model.canReopenEditor && model.canStartDocument)
            model.reopenEditor()
            #expect(model.activeEditor?.key == entry.id && !model.showingPlannerHome)
            model.closeEditor()
        }
    }

    private final class SheetHost: NSWindow {
        var child: NSWindow?
        override var attachedSheet: NSWindow? { child }
    }

    @Test("尚未上报编辑状态的嵌套窗口也能拦截快速打开和外部回链")
    func nestedSheet() async throws {
        try await isolated { model, entry in
            // WorkspaceTestStartup loads the library without running app launch.
            model.started = true
            model.openPlannerHome(.calendar)
            let host = SheetHost(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
            let child = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
            model.planner.hostWindow = host
            host.child = child
            let url = try #require(URL(string: entry.id.link))
            try #require(model.plannerHomeHasSheet && !model.plannerHomeLocked)
            model.panel = .quickOpen
            #expect(model.panel == nil && model.plannerHomeSection == .calendar)
            model.openURL(url)
            model.newDocument()
            #expect(model.errorMessage != nil && model.showingPlannerHome && model.editorTabs.isEmpty)
            host.child = nil
            model.errorMessage = nil
            #expect(!model.plannerHomeHasSheet)
            model.panel = .quickOpen
            #expect(model.panel?.id == Panel.quickOpen.id)
            model.panel = nil
            model.openURL(url)
            #expect(!model.showingPlannerHome && model.current == entry.id)
        }
    }

    @Test("主页表单明确交接的报告仍可打开为笔记")
    func reportHandoff() async throws {
        try await isolated { model, entry in
            model.openPlannerHome(.calendar)
            model.planner.homeDialog = true
            try #require(model.presentingPlanner && model.canSwitchEditor && !model.canStartDocument)
            let report = Document(title: Sample.task, body: Sample.body)
            model.openEditor(entry.library, report, [])
            let writer = try #require(model.activeEditor)
            #expect(!model.showingPlannerHome && writer.key.document == report.id)
            let discarded = await writer.finish(.discard)
            #expect(discarded)
        }
    }

    @Test("仅主页日历让出四象限和任务看板的标签快捷键")
    func editorShortcuts() async throws {
        try await isolated { model, _ in
            let reserved = [PlanQuadrantUI.key.character, TaskBoardUI.key.character]
            model.openPlannerHome(.calendar)
            for key in TabPolicy.numberKeys {
                #expect((model.editorTabShortcut(for: key) == nil) == reserved.contains(key))
            }
            model.openPlannerHome(.taskBoard)
            for key in reserved { #expect(model.editorTabShortcut(for: key) != nil) }
            #expect(model.closePlannerHome())
            for key in reserved { #expect(model.editorTabShortcut(for: key) != nil) }
        }
    }

    @Test("原位写作的未保存正文留在同一标签，计划编辑中不能切走")
    func preserveLibraryDraft() async throws {
        try await isolated { model, entry in
            model.openFolderArticle(entry)
            let writer = try #require(model.libraryEditor)
            writer.input.body = Sample.revised
            model.openPlannerHome(.quadrants)
            try #require(model.plannerHomeSection == .quadrants && model.panel == nil)
            #expect(model.activeEditor == nil && model.visibleEditorTabs.map(\.id) == [writer.id])
            model.editingPlan = true
            model.activateEditor(writer.id)
            #expect(model.plannerHomeSection == .quadrants && model.activeEditor == nil)
            model.editingPlan = false
            model.activateEditor(writer.id)
            try #require(model.plannerHomeSection == nil && model.activeEditor === writer)
            #expect(writer.input.body == Sample.revised && writer.needsDecision)
            let discarded = await writer.finish(.discard)
            #expect(discarded)
        }
    }

    @Test("隐藏阅读命令，保留资料回链和不会阻止同步的子表单")
    func protectedHandoff() async throws {
        try await isolated { model, entry in
            model.displayLibraryArticle(entry)
            try #require(model.activeReader?.id == entry.id)
            model.openPlannerHome(.quadrants)
            try #require(model.showingPlannerHome)
            #expect(model.activeReader == nil && model.readingDestination == nil)
            model.planner.homeDialog = true
            model.panel = .quickOpen
            model.openPlannerHome(.taskBoard)
            model.chooseTag(Sample.task)
            #expect(!model.editingPlan && model.panel == nil && model.filters.tag == nil)
            #expect(model.plannerHomeSection == .quadrants && !model.closePlannerHome())
            model.planner.homeDialog = false
            model.planner.homeDraft = true
            let linked = PlanItem(title: Sample.task, key: entry.id)
            #expect(throws: (any Error).self) { try model.revealPlan(linked) }
            #expect(model.showingPlannerHome)
            model.planner.homeDraft = false
            try model.revealPlan(linked)
            #expect(!model.showingPlannerHome && model.current == entry.id)
        }
    }

    @Test("原位文字尚在组合输入时保留原编辑器")
    func preserveMarkedInput() async throws {
        try await isolated { model, entry in
            model.openFolderArticle(entry)
            let writer = try #require(model.libraryEditor)
            let session = MarkdownSession()
            let view = MarkdownTextView(frame: .zero)
            defer { withExtendedLifetime((session, view)) {} }
            session.view = view
            writer.markdown = session
            view.updatingMark = true
            try #require(writer.pendingInput)
            model.openPlannerHome(.today)
            #expect(model.plannerHomeSection == nil && model.libraryEditor === writer)
            view.updatingMark = false
            model.openPlannerHome(.today)
            #expect(model.plannerHomeSection == .today && model.activeEditor == nil)
        }
    }

    @Test("独立弹窗保留原始入口与任务参数，主页不抢占已有弹窗")
    func exclusivePanels() async throws {
        try await isolated { model, _ in
            model.showPlans()
            guard case .planner(nil, false) = model.panel else {
                Issue.record("未保留独立计划中心入口")
                return
            }
            model.openPlannerHome(.taskBoard)
            #expect(model.plannerHomeSection == nil && model.panel?.id == Panel.planner(nil).id)
            model.panel = nil
            let seed = PlanItem(title: Sample.task)
            model.showPlans(seed: seed)
            guard case .planner(let item, false) = model.panel else {
                Issue.record("未进入任务弹窗")
                return
            }
            #expect(item == seed && model.plannerHomeSection == nil)
        }
    }
}
