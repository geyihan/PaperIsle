import SwiftUI
import IsleCore
import IslePlanning
import OSLog

struct GoalActionCreationSheet: View {
    private enum Copy {
        static let uncertainIcon = "exclamationmark.triangle"
        static let uncertainTitle = "创建结果待确认"
        static let uncertainMessage = "未能确认任务是否已创建，请先检查现有任务再决定是否关联，勿重复创建。"
        static let dismiss = "关闭"
        static let unavailableTask = "任务已创建，但当前范围暂不可见，请确认后直接关联已有任务，勿重复创建。"
        static let storeUnavailable = "任务已创建，但目标数据暂不可用或存在待重试记录，请稍后直接关联已有任务，勿重复创建。"
        static let contextChanged = "任务已创建，但目标周期、状态或周次已变化，请核对后直接关联已有任务，勿重复创建。"
        static let conflict = "任务已创建，但已主关联到其他目标，已保留原关联；请直接查看已有任务，勿重复创建。"
        static func target(_ title: String) -> String { "目标：\(title)" }
        static func week(_ index: Int) -> String { "第 \(index) 周候选 · 日期另排" }
        static func linkFailed(_ detail: String) -> String { "任务已创建，但未能自动关联（\(detail)）。请直接关联已有任务，勿重复创建。" }
    }
    @ObservedObject var model: Workspace
    let cycle: GoalCycle, goal: GoalItem, weekIndex: Int
    let onSaved: (PlanItem, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var request: PlanCreationRequest
    @UIState private var uncertaintyMessage: String?
    @UIState private var didFinish = false
    init(model: Workspace, cycle: GoalCycle, goal: GoalItem, weekIndex: Int, onSaved: @escaping (PlanItem, String?) -> Void) {
        self.model = model; self.cycle = cycle; self.goal = goal; self.weekIndex = weekIndex; self.onSaved = onSaved
        _request = UIState(initialValue: PlanCreationRequest(version: model.plans.generation, day: nil))
    }

    var body: some View {
        VStack(spacing: .zero) {
            HStack {
                Text(Copy.target(goal.title)).font(.headline).lineLimit(1)
                Spacer()
                Text(Copy.week(weekIndex)).font(.subheadline).foregroundStyle(.secondary).layoutPriority(1)
            }.padding(.horizontal).padding(.vertical, MistLayout.toolbarInset)
            Divider()
            if let uncertaintyMessage {
                VStack(spacing: MistLayout.interval) {
                    Image(systemName: Copy.uncertainIcon).font(.largeTitle).foregroundStyle(.orange)
                    Text(Copy.uncertainTitle).font(.headline)
                    Text(uncertaintyMessage).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button(Copy.dismiss) { dismiss() }.buttonStyle(.borderedProminent)
                }.padding(MistLayout.interval).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { PlanCreationView(model: model, request: request, fixedGoal: true, finish: handleFinish) }
        }
    }

    private func handleFinish(_ item: PlanItem?, _ message: String?) {
        guard !didFinish, uncertaintyMessage == nil else { return }
        guard let item else { uncertaintyMessage = combine(message, Copy.uncertainMessage); GoalArchivePolicy.log.warning("Task creation finished without item"); return }
        didFinish = true
        onSaved(item, combine(message, linkCreatedTask(item)))
    }

    private func linkCreatedTask(_ item: PlanItem) -> String? {
        guard GoalTaskAccess.visibleItems(model: model, store: model.plans).contains(item) else { return Copy.unavailableTask }
        let store = model.goals
        guard store.issue == nil, store.pendingReceipt?.needsLinkRetry != true else { return Copy.storeUnavailable }
        guard let currentCycle = store.cycles.first(where: { $0.id == cycle.id }), weekIndex > 0, weekIndex <= currentCycle.executionWeeks else { return Copy.contextChanged }
        switch currentCycle.effectiveStatus(at: store.clock()) { case .draft, .active, .scheduled: break; default: return Copy.contextChanged }
        guard let currentGoal = store.goals(in: currentCycle.id).first(where: { $0.id == goal.id && $0.status == .active }) else { return Copy.contextChanged }
        let origin = GoalStore.sourceOrigin(for: item.origin)
        if store.links(for: currentCycle.id).contains(where: { $0.isPrimaryGoal && $0.reviewIdentity == item.reviewIdentity && $0.origin == origin && $0.goalID != currentGoal.id }) { return Copy.conflict }
        do { _ = try store.linkTask(item, toGoal: currentGoal.id, isPrimary: true, candidateWeekIndex: weekIndex); return nil }
        catch { GoalArchivePolicy.log.error("Goal action linkTask failed"); return Copy.linkFailed(error.localizedDescription) }
    }
    private func combine(_ first: String?, _ second: String?) -> String? {
        let parts = [first, second].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }; return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}
