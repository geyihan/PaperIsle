import SwiftUI
import IsleCore

struct ActionSettings: View {
    @ObservedObject var model: Workspace
    let waiting: Bool
    private struct Session: Identifiable {
        let id: UUID
        let rules: ActionRules
    }
    @UIState private var session: Session?

    var body: some View {
        Button(waiting ? "等待回复设置…" : "今日聚焦与项目检查…") {
            model.planner.actions.reload()
            session = Session(id: model.plans.generation, rules: model.planner.actions.values.rules)
        }
        .sheet(item: $session) { captured in
            ActionSettingsEditor(model: model, store: model.plans, waiting: waiting,
                                 original: captured.rules, version: captured.id)
        }
    }
}

private struct ActionSettingsEditor: View {
    typealias Limits = ActionRules.Limits
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    let waiting: Bool
    let original: ActionRules
    let version: UUID
    @UIState private var rules = ActionRules()
    @UIState private var error: String?
    @Environment(\.dismiss) private var dismiss

    var tags: [PlanFacet] {
        guard model.omniEnabled, let catalog = store.catalog else { return [] }
        return (catalog.tags ?? []).filter {
            catalog.tagMeta?[$0.id]?.status == .onHold && catalog.droppedTagIDs?.contains($0.id) != true
        }
    }

    var body: some View {
        Form {
            if waiting {
                Picker("等待标签", selection: $rules.waitingTag) {
                    Text("未绑定").tag(String?.none)
                    ForEach(tags) { tag in
                        Text(tag.fullName + PlanPolicy.separator + tag.id).tag(Optional(tag.id))
                    }
                    if let id = rules.waitingTag, !tags.contains(where: { $0.id == id }) {
                        Text("原标签已不可用").tag(Optional(id))
                    }
                }
                Text("从 OmniFocus 选择暂停状态的标签，仅此标签用于等待回复。").font(.caption)
                Stepper("默认 \(rules.followDays) 个工作日后跟进", value: $rules.followDays, in: Limits.follow)
                Toggle("默认关联原任务资料", isOn: $rules.attach)
            } else {
                Toggle("显示今日聚焦推荐", isOn: $rules.recommend)
                Stepper("默认推荐 \(rules.count) 项", value: $rules.count, in: Limits.count)
                Stepper("项目停滞检查 \(rules.stalled) 天", value: $rules.stalled, in: Limits.stale)
                Stepper("长期积压检查 \(rules.backlog) 天", value: $rules.backlog, in: Limits.stale)
                Stepper("改期 \(rules.churn) 次后提醒", value: $rules.churn, in: Limits.moves)
            }
            if let issue = error ?? model.planner.actions.problem { Text(issue).foregroundStyle(.red) }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }.keyboardShortcut(.defaultAction)
            }
        }.padding().frame(width: Desktop.sheetWidth).onAppear { rules = original }
    }

    func save() {
        do {
            let settings = model.planner.actions
            guard !model.inProgress, settings.values.rules == original, store.generation == version,
                  !waiting || (model.omniEnabled && (rules.waitingTag == nil || tags.contains { $0.id == rules.waitingTag }))
            else { throw OmniSafety.stale }
            try store.checkRevision(version)
            var value = settings.values
            value.rules = rules
            try settings.save(value)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
