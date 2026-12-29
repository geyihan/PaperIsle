import Foundation
import IsleCore
import SwiftUI
import Testing
@testable import PaperIsle

@Suite("批量排期选择与时长输入")
struct SmartBatchPanelDraftTests {
    private enum Sample {
        static let date = "2026-12-28"
        static let title = "阅读与整理"
        static let hour = PlanClock.minutesPerHour
        static let half = PlanCapacitySettings.defaultBlock
        static let quarter = DayTimelineLayout.minBlockMinutes
        static let overage = hour + quarter
        static let remote = "fixture-task"
        static let malformed = ["", " 15", "0", "-2", "1.5", "２０", "60\n", "999999"]
    }

    private let day: Date
    private let task = PlanItem(title: Sample.title, estimatedMinutes: Sample.hour, actualMinutes: Sample.half)

    init() throws { day = try WeekPolicy.decode(Sample.date) }

    private func input(_ items: [PlanItem]) -> SmartBatchInput {
        // The backlog keeps whole-task behavior. Evening now uses the remaining-work policy.
        SmartBatchInput(source: .backlog, day: day, version: UUID(), omniEnabled: false, items: items)
    }

    @Test("派生清单的辅助父标题不影响实际选中与请求顺序")
    func hierarchyContextDoesNotChangeRequestSelection() throws {
        let parent = PlanItem(title: Sample.title)
        let child = PlanItem(title: Sample.title, localParentID: parent.id)
        let hierarchy = try PlannerListHierarchy(items: [parent, child], catalog: nil)
        let scope = SmartBatchInput(source: .backlog, day: day, version: UUID(), omniEnabled: false,
                                    items: [child], hierarchy: hierarchy)
        let rows = try scope.hierarchy.outline(for: scope.items).rows
        #expect(rows.map(\.id) == [parent.id, child.id])
        #expect(rows.map(\.title) == [parent.title, nil])
        #expect(try SmartBatchPanelDraft(input: scope).request(for: scope).selected == [child.id])
    }

    @Test("已投入时间只作提示，不默认减少排期，取消选择清除对应时长")
    func explicitMinutes() throws {
        let second = PlanItem(title: Sample.title)
        let scope = input([task, second])
        var draft = SmartBatchPanelDraft(items: scope.items)
        #expect(try draft.request(for: scope).minutes.isEmpty)
        #expect(SmartBatchPanelDraft.suggestion(for: task, fallback: Sample.quarter) == Sample.hour - Sample.half)
        #expect(SmartBatchPanelDraft.suggestion(for: second, fallback: Sample.quarter) == Sample.quarter)
        draft.durations[task.id] = String(Sample.quarter)
        let request = try draft.request(for: scope)
        #expect(request.selected == [task.id, second.id])
        #expect(request.version == scope.version)
        #expect(request.minutes == [task.id: Sample.quarter])
        #expect(scope.items.first == task)
        draft.select(task.id, checked: false)
        let revised = try draft.request(for: scope)
        #expect(revised.selected == [second.id])
        #expect(revised.minutes.isEmpty)
        draft.select(second.id, checked: false)
        #expect(throws: Problem.self) { try draft.request(for: scope) }
        var over = task
        over.actualMinutes = Sample.overage
        #expect(SmartBatchPanelDraft.suggestion(for: over, fallback: Sample.half) == Sample.hour)
    }

    @Test("拒绝空时长、越界时长、无效格式和外部任务时长覆盖")
    func durationValidation() throws {
        let scope = input([task])
        var draft = SmartBatchPanelDraft(items: scope.items)
        for text in Sample.malformed + [String(Sample.overage)] {
            draft.durations[task.id] = text
            #expect(throws: Problem.self) { try draft.request(for: scope) }
        }
        let remote = PlanItem(title: Sample.title, origin: .omniFocus, remoteID: Sample.remote)
        #expect(SmartBatchPanelDraft.minutes(String(Sample.hour), for: remote) == nil)
        let free = PlanItem(title: Sample.title)
        #expect(SmartBatchPanelDraft.minutes(String(Sample.hour), for: free) == Sample.hour)
    }

    @Test("预览拒绝范围之外、已固定、分段及重复身份")
    func selectionScope() throws {
        let scope = input([task])
        var draft = SmartBatchPanelDraft(items: scope.items)
        var pinned = task
        pinned.planned = day
        pinned.schedulePinned = true
        var split = task
        try split.setScheduleParts([.init(day: day, clock: PlanCapacitySettings().workdayStart, minutes: Sample.hour)])
        for candidate in [input([task, task]), input([pinned]), input([split])] {
            #expect(throws: Problem.self) { try draft.request(for: candidate) }
        }
        draft.select(UUID(), checked: true)
        #expect(throws: Problem.self) { try draft.request(for: scope) }
    }

    @Test("超量时不静默截断选择，逐项勾选遵守上限")
    func overflow() throws {
        let items = (0...SmartBatchRequest.maximumCount).map { _ in PlanItem(title: Sample.title) }
        var draft = SmartBatchPanelDraft(items: items)
        #expect(draft.selected.isEmpty)
        for item in items { draft.select(item.id, checked: true) }
        let request = try draft.request(for: input(items))
        #expect(request.selected == Set(items.prefix(SmartBatchRequest.maximumCount).map(\.id)))
    }

    @MainActor @Test("已失效的批量预览仅显示提示，不能读取外部日历或写入计划")
    func stalePreview() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let model = Workspace(files: WorkspaceFiles(home: home))
        let version = model.plans.generation
        let scope = input([task])
        for mode in [ColorScheme.light, .dark] {
            let view = SmartBatchPanel(model: model, store: model.plans, input: scope, cancel: {}) { _ in
                Issue.record("已失效的批量预览意外提交")
            }
            let host = NSHostingView(rootView: view.environment(\.colorScheme, mode))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width > .zero && host.fittingSize.width <= PlannerLayout.min.width)
            #expect(host.fittingSize.height > .zero && host.fittingSize.height <= PlannerLayout.min.height)
        }
        #expect(model.plans.generation == version)
        #expect(!model.omniWrites.busy)
    }
}
