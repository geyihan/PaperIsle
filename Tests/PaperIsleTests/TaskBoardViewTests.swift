import SwiftUI
import Testing
import IsleCore
@testable import PaperIsle

struct TaskBoardViewTests {
    @Test func refreshPreservesOnlyAnIdenticalVisibleScope() {
        let version = UUID()
        func request(_ version: UUID, enabled: Bool = true, filter: PlanFilter = .init(),
                     query: String = "", rules: ActionRules = .init()) -> TaskBoardView.Request {
            let input = TaskBoardView.Input(version:version,enabled:enabled,filter:filter,
                                            rules:rules,zone:.current,clock:Date())
            return .init(input:input,query:query,reload:UUID())
        }
        let initial = request(version)
        #expect(initial.keepsLayout(for:request(version)))
        #expect(!initial.keepsLayout(for:request(UUID())))
        #expect(!initial.keepsLayout(for:request(version,enabled:false)))
        #expect(!initial.keepsLayout(for:request(version,filter:.init(source:.local))))
        #expect(!initial.keepsLayout(for:request(version,query:"另一项")))
        var rules = ActionRules()
        rules.waitingTag = "new"
        #expect(!initial.keepsLayout(for:request(version,rules:rules)))
    }

    @MainActor @Test func layoutDoesNotWritePlanOrPreferences() async throws {
        _ = NSApplication.shared
        let home = try CompleteAwaitTests.home()
        defer { try? FileManager.default.removeItem(at:home) }
        let model = Workspace(files: WorkspaceFiles(home:home))
        let store = model.plans
        let task = PlanItem(title:String(repeating:"标题", count:80))
        try store.save(task, replacing:nil)
        let version = store.generation
        for scheme in [ColorScheme.light,.dark] {
            let board = TaskBoardView(model:model,store:store,filter:.init(),clearSelection:{},edit:{ _ in })
            let host = NSHostingView(rootView:board.environment(\.colorScheme,scheme))
            host.setFrameSize(.init(width:620,height:410))
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width <= 620)
            let editor = TaskBoardSettings(state:.init()) { _ in Issue.record("未确认时不可保存") }
            let form = NSHostingView(rootView:editor.environment(\.colorScheme,scheme))
            form.layoutSubtreeIfNeeded()
            #expect(form.fittingSize.width == TaskBoardUI.settingsWidth)
        }
        #expect(store.generation == version)
        #expect(store.items == [task])
        #expect(!FileManager.default.fileExists(atPath:home.appending(path:TaskBoardPolicy.file).path))
    }
}
