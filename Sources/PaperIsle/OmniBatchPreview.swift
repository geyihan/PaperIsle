import SwiftUI
import IsleCore

struct OmniBatchPreview: View {
    @ObservedObject var model: Workspace
    let batch: OmniBatch
    private let hierarchy: PlannerListHierarchy
    let finish: (OmniBatch.Outcome) -> Void
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @Environment(\.dismiss) private var dismiss
    @UIState private var selected: Set<UUID>
    @UIState private var approval: OmniAutomation.Permit
    @UIState private var outcome: OmniBatch.Outcome?
    @UIState private var busy = false
    @UIState private var confirming = false
    @UIState private var problem: String?

    init(model: Workspace, batch: OmniBatch, hierarchy: PlannerListHierarchy,
         finish: @escaping (OmniBatch.Outcome) -> Void) {
        self.model = model
        self.batch = batch
        self.hierarchy = hierarchy
        self.finish = finish
        store = model.plans
        sync = model.omniRefresh
        _approval = State(initialValue: model.omniRefresh.permit)
        _selected = State(initialValue: batch.entries.count <= OmniBatch.Policy.limit
            ? Set(batch.entries.map(\.id)) : [])
    }

    private var stale: Bool {
        !approval.current || !model.omniEnabled || sync.requiresRefresh ||
            store.generation != batch.version || batch.zone != .current
    }

    var body: some View {
        // Preserve the order of the external writes. Parent captions are local to this preview.
        let context: PlannerListHierarchy = stale ? .empty : hierarchy
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("OmniFocus 改期预览").font(.title3.weight(.semibold))
            Text("仅调整勾选项的独立计划日，保留原时刻。写回成功后本机排期跟随更新。本机任务和改期原因不会发送。")
            HStack {
                Text("已选 \(selected.count) / \(batch.entries.count)，每批最多 \(OmniBatch.Policy.limit) 项")
                Spacer()
                Button("清空选择") { selected.removeAll() }.disabled(busy || outcome != nil)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                    ForEach(batch.entries) { row in
                        if let parent = context.parentTitle(of: row.id) {
                            PlannerParentCaption(title: parent)
                        }
                        Toggle(isOn: Binding(get: { selected.contains(row.id) }, set: { on in
                            if on { selected.insert(row.id) } else { selected.remove(row.id) }
                        })) {
                            VStack(alignment: .leading, spacing: MistLayout.compact) {
                                Text(verbatim: row.item.title).font(.headline)
                                Text("外部 \(row.original.formatted()) → \(row.desired.formatted())")
                                if row.item.planned != row.item.remotePlan {
                                    Text("本机覆盖值 " + (row.item.planned?.formatted(Desktop.dateFormat) ?? "未排期"))
                                        .foregroundStyle(PlanCalendarLayout.amber)
                                }
                                if let due = row.due { Text("截止 \(due.formatted())") }
                                if let state = outcome?.states[row.id] { Text(state.label).bold() }
                            }
                        }
                        .toggleStyle(.checkbox)
                        .disabled(busy || outcome != nil || stale ||
                                  (selected.count >= OmniBatch.Policy.limit && !selected.contains(row.id)))
                    }
                    if !batch.excluded.isEmpty {
                        Divider()
                        Text("已排除 \(batch.excluded.count) 项").font(.headline)
                        ForEach(batch.excluded, id: \.item.id) { row in
                            Text(verbatim: context.timelineLabel(row.item.title, for: row.item.id)
                                 + PlanCalendarLayout.separator + row.reason).foregroundStyle(Ink.secondary)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let outcome {
                Text("已核实 \(outcome.verified) 项。" + (outcome.complete ? "" : OmniBatch.Policy.unknown))
            } else if let warning = problem ?? (stale && !busy ? OmniBatch.Policy.stale.message : nil) {
                Text(warning).foregroundStyle(.red)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                if outcome == nil {
                    Button("写回所选…") { confirming = true }.mistPrimaryAction()
                        .disabled(busy || stale || selected.isEmpty)
                }
            }
        }
        .padding(PlannerLayout.margin).frame(width: Desktop.sheetWidth, height: PlannerLayout.editorHeight)
        .mistSheet().foregroundStyle(Ink.primary).interactiveDismissDisabled(busy)
        .alert("确认改期 \(selected.count) 项 OmniFocus 任务？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("写回", action: submit)
        } message: {
            Text("外部任务将按预览顺序更新。中途失败时已写入的项目不会自动回滚。")
        }
    }

    private func submit() {
        guard !busy, !stale, outcome == nil else { return }
        busy = true
        problem = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                guard !stale else { throw OmniBatch.Policy.stale }
                let result = try await batch.submit(ids: selected, store: store, sync: sync,
                    preferences: { model.extensions }, links: model.verifiedOmniLinks)
                outcome = result
                finish(result)
            } catch { problem = error.localizedDescription }
        }
    }
}
