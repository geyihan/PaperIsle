import SwiftUI
import IsleCore

struct ExecutionPicker: View {
    nonisolated static let title = "OmniFocus 多项操作"
    let model: Workspace
    @ObservedObject var store: PlanStore
    let customer: OmniCustomerScope?
    @Environment(\.dismiss) private var dismiss
    @UIState private var mode = ExecutionBatch.Mode.edit
    @UIState private var list: ExecutionBatch.List?
    @UIState private var batch: ExecutionBatch?
    @UIState private var selection = Set<UUID>()
    @UIState private var input = ""
    @UIState private var query = ""
    @UIState private var problem: String?
    @UIState private var permit: OmniAutomation.Permit?

    var body: some View {
        if let batch {
            ExecutionSheet(model: model, title: batch.mode.rawValue, count: batch.count, version: batch.version,
                           draft: { try batch.draft(at: $0, version: $1, store: store) }, batch: batch)
        } else {
            VStack(alignment: .leading, spacing: MistLayout.interval) {
                HStack {
                    Text(Self.title).font(.title2.bold())
                    Spacer()
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                if let list, list.version == store.generation {
                    Text(verbatim: list.scope.label).lineLimit(1)
                    Picker("操作", selection: $mode) {
                        ForEach(ExecutionBatch.Mode.allCases, id: \.self) { action in
                            Text(action.rawValue).tag(action)
                        }
                    }.pickerStyle(.segmented)
                    .onChange(of: mode) { _, _ in selection = []; problem = nil }
                    Text(mode.guidance)
                    if mode == .create {
                        TextEditor(text: $input).font(.body)
                    } else if mode == .drop && !list.canDrop {
                        Text(OmniAction.unsupported.message)
                    } else {
                        TextField("筛选任务或项目", text: $query)
                        let visible = list.rows.filter { row in
                            row.done == (mode == .reopen) && (query.isEmpty ||
                                row.title.localizedCaseInsensitiveContains(query) || row.path.localizedCaseInsensitiveContains(query))
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: MistLayout.gap) {
                                if visible.isEmpty { Text("没有匹配的独立普通任务") }
                                ForEach(visible) { row in
                                    Toggle(isOn: Binding(get: { selection.contains(row.id) }, set: { chosen in
                                        if chosen { selection.insert(row.id) } else { selection.remove(row.id) }
                                    })) {
                                        Text(verbatim: row.title).lineLimit(1)
                                        Text(verbatim: row.path).font(.caption).lineLimit(1)
                                    }.disabled(selection.count >= OmniBatch.Policy.limit && !selection.contains(row.id))
                                }
                            }
                        }
                        let hidden = selection.subtracting(visible.map(\.id))
                        if !hidden.isEmpty {
                            Button("取消选择筛选外的 \(hidden.count) 项") { selection.subtract(hidden) }
                        }
                    }
                    HStack {
                        Text(mode == .create ? "每轮最多 \(OmniBatch.Policy.limit) 项" :
                            "已选 \(selection.count) / \(OmniBatch.Policy.limit) 项")
                        Spacer()
                        Button("开始逐项核对") { start(list) }.buttonStyle(.borderedProminent)
                            .disabled(mode == .create ? input.isEmpty : selection.isEmpty)
                    }
                } else if list != nil { Text(OmniSafety.stale.message) }
                if let problem { Text(problem).foregroundStyle(.red) }
                Spacer(minLength: .zero)
            }
            .padding(PlannerLayout.margin)
            .frame(width: Desktop.sheetWidth, height: PlannerLayout.editorHeight)
            .onAppear {
                guard list == nil else { return }
                do {
                    permit = model.omniRefresh.permit
                    list = try .init(store: store, customer: customer)
                } catch { problem = error.localizedDescription }
            }
        }
    }

    private func start(_ list: ExecutionBatch.List) {
        do {
            guard permit?.current == true, model.companionEnabled, !model.omniRefresh.requiresRefresh else { throw OmniSafety.stale }
            try store.checkRevision(list.version)
            batch = try .init(list: list, mode: mode, selection: selection, input: input)
        } catch { problem = error.localizedDescription }
    }
}

struct ExecutionDropCard: View {
    let model: Workspace
    let batch: ExecutionBatch
    let index: Int
    let draft: OmniEditDraft
    let summary: String
    let validate: () throws -> Void
    let finish: (ExecutionQueue.Result) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var confirming = false
    @UIState private var busy = false
    @UIState private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(summary)
            Text(verbatim: draft.values.title).font(.title2.bold())
            Text(verbatim: batch.rows[index].path)
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Button("结束本轮") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("跳过") { finish(.skipped) }
                Button("放弃任务…", role: .destructive) { confirming = true }
            }
        }
        .padding(PlannerLayout.margin).frame(width: Desktop.sheetWidth).disabled(busy)
        .interactiveDismissDisabled(busy)
        .alert("在 OmniFocus 放弃当前任务？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("确认放弃", role: .destructive) { submit() }
        } message: { Text(verbatim: draft.values.title) }
    }

    private func submit() {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try validate()
                let store = model.plans
                try store.checkRevision(draft.version)
                let row = batch.rows[index]
                guard let item = store.items.first(where: { $0.id == row.id }),
                      try OmniTarget.Index(store).target(item) == row.target else { throw OmniSafety.stale }
                let route = try batch.scope.route(from: draft.before, to: draft.values)
                guard case .saved = try await OmniAction.run(.drop, date: nil, item: item, version: draft.version,
                    store: store, sync: model.omniRefresh, preferences: { model.extensions },
                    execution: route, links: model.verifiedOmniLinks) else { throw OmniSafety.unknown }
                finish(.saved(store.generation))
            } catch {
                if model.omniRefresh.requiresRefresh { finish(.unknown) }
                else { problem = error.localizedDescription }
            }
        }
    }
}
