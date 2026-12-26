import SwiftUI
import IsleCore

extension Workspace {
    var awaitOperation: AwaitOperation {
        let prefs = planner.actions
        return AwaitOperation(store: plans, sync: omniRefresh, journal: .init(home: prefs.home),
                              settings: prefs, reader: .init(), transport: AwaitCommand.transport,
                              preferences: { self.extensions }, links: verifiedOmniLinks,
                              available: { self.materialEntry($0) != nil })
    }
}

private struct AwaitRequestKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (PlanItem) -> Void)? = nil
}
extension EnvironmentValues {
    var requestAwait: (@MainActor @Sendable (PlanItem) -> Void)? {
        get { self[AwaitRequestKey.self] }
        set { self[AwaitRequestKey.self] = newValue }
    }
}

struct AwaitButton: View {
    @ObservedObject var model: Workspace
    let item: PlanItem
    var finished: ((PlanItem) -> Void)?
    @UIState private var open = false
    static let label = "完成并等待…"
    var body: some View {
        if model.omniEnabled && item.origin == .omniFocus && !item.missing &&
            (item.status == .todo || item.status == .doing) {
            Button(Self.label) { open = true }
                .sheet(isPresented: $open) {
                    AwaitPanel(model: model, item: item, finished: finished)
                }
        }
    }
}

struct AwaitPanel: View {
    @ObservedObject var model: Workspace
    let item: PlanItem
    var finished: ((PlanItem) -> Void)?
    @UIState private var version: UUID?
    @UIState private var permit: OmniAutomation.Permit?
    @UIState private var libraries = [CustomerWorkbenchDocuments.Revision]()
    @UIState private var title = ""
    @UIState private var follow = Date()
    @UIState private var tag: PlanFacet?
    @UIState private var parent: String?
    @UIState private var attach = false
    @UIState private var issue: String?
    @UIState private var busy = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text("完成并等待").font(.title2.bold())
            Text("核实等待任务后，将在 OmniFocus 完成「\(item.title)」。")
            if let tag {
                TextField("等待任务名称", text: $title)
                Text([item.project?.fullName, parent, tag.fullName].compactMap { $0 }.joined(separator: PlanPolicy.separator))
                DatePicker("延后至", selection: $follow, in: PlanPolicy.earliest...PlanPolicy.latest)
                Text("按本地日历跳过周末，不自动扣除法定节假日。").font(.caption)
                if !item.documentKeys.isEmpty {
                    Toggle("在本机关联原任务的 \(item.documentKeys.count) 篇资料", isOn: $attach)
                }
            }
            if let issue { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if let version, let tag {
                    Button("完成并创建等待任务") { run(version, tag) }
                        .buttonStyle(.borderedProminent).disabled(title.clean.isEmpty)
                }
            }
        }.padding().frame(width: Desktop.sheetWidth)
            .disabled(busy).interactiveDismissDisabled(busy)
            .onAppear { prepare() }
    }

    func prepare() {
        do {
            let operation = model.awaitOperation
            guard try operation.journal.read().pending == nil else { throw AwaitJournal.Policy.stale }
            let rules = operation.settings.values.rules
            guard let id = rules.waitingTag, let facet = model.plans.catalog?.tags?.first(where: { $0.id == id })
            else { throw Problem("请先在设置的 OmniFocus 页面绑定等待回复标签。") }
            let target = try operation.preflight(item, tag: id)
            if let id = target.parent { parent = model.plans.items.first { $0.remoteID == id }?.title }
            let now = Date()
            let minute = PlanPolicy.calendar.dateInterval(of: .minute, for: now)?.start ?? now
            follow = try AwaitRecord.followDate(from: minute, days: rules.followDays)
            permit = model.omniRefresh.permit
            libraries = model.shelves.map(CustomerWorkbenchDocuments.Revision.init)
            title = "等待「\(item.title)」回复"
            attach = rules.attach
            tag = facet
            version = model.plans.generation
        } catch { issue = error.localizedDescription }
    }

    func run(_ version: UUID, _ tag: PlanFacet) {
        guard !busy, !model.inProgress, model.omniEnabled else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                guard let permit, permit.current,
                      !attach || item.documentKeys.isEmpty || libraries == model.shelves.map(CustomerWorkbenchDocuments.Revision.init)
                else { throw OmniSafety.stale }
                try await model.awaitOperation.start(item: item, title: title, tag: tag.id,
                    follow: follow, attach: attach, version: version, permit: permit)
                dismiss()
                if let saved = model.plans.items.first(where: { $0.id == item.id }) { finished?(saved) }
            } catch {
                issue = error.localizedDescription
                if model.omniRefresh.requiresRefresh { self.version = nil }
            }
        }
    }
}

struct AwaitRecoveryBar: View {
    @ObservedObject var model: Workspace
    @ObservedObject var store: PlanStore
    @ObservedObject var sync: OmniRefreshController
    @UIState private var pending: AwaitRecord?
    @UIState private var problem: String?
    @UIState private var busy = false
    @UIState private var discard = false
    @UIState private var resume = false
    @UIState private var confirmation: (AwaitRecord, OmniAutomation.Permit)?

    var body: some View {
        VStack(alignment: .leading) {
            if let record = pending {
                HStack {
                    Label(message(record), systemImage: "exclamationmark.triangle").lineLimit(2)
                    Spacer()
                    Button("同步核对") { sync.startManual() }.disabled(!sync.canStartManual)
                    if record.waiting != nil {
                        Button("继续核对…") { confirmation = (record, sync.permit); resume = true }.disabled(sync.requiresRefresh)
                    }
                    Button("保留现状…") { confirmation = (record, sync.permit); discard = true }.disabled(sync.requiresRefresh)
                }.disabled(busy).padding(.horizontal)
                .confirmationDialog("已在 OmniFocus 核对两项任务？此操作仅结束本机恢复记录，保留现状。", isPresented: $discard, titleVisibility: .visible) {
                    Button("结束核对", role: .destructive) { perform(record, stop: true) }
                }
                .confirmationDialog("将核实已创建的等待任务。仅在确认从未提交完成请求时，继续完成原任务并关联资料。", isPresented: $resume, titleVisibility: .visible) {
                    Button("继续核对并处理") { perform(record, stop: false) }
                }
            }
            if let problem { Text(problem).foregroundStyle(.red) }
        }
        .onAppear { load() }
        .onChange(of: sync.canStartManual) { _, _ in load() }
        .onChange(of: sync.requiresRefresh) { _, _ in load() }
        .onChange(of: store.generation) { _, _ in load() }
    }

    private func message(_ record: AwaitRecord) -> String {
        let name = store.items.first { $0.remoteID == record.source && !$0.missing &&
            ((try? store.preferences.workScope.resolve(catalog: store.catalog).includes($0)) == true) }?.title ?? "原任务"
        switch record.phase {
        case .creating: return "\(name) · 创建结果未知，请在 OmniFocus 核对，勿重复提交"
        case .identified, .created: return "\(name) · 已收到等待任务标识，原任务尚未提交完成"
        case .completing: return "\(name) · 待核对完成结果，不会重复提交"
        case .linking: return "\(name) · 已完成，待核对本机资料关联"
        }
    }
    private func load() {
        do { pending = try model.awaitOperation.journal.read().pending; problem = nil }
        catch { pending = nil; problem = AwaitJournal.Policy.unavailable.message }
    }
    private func perform(_ record: AwaitRecord, stop: Bool) {
        guard !busy, model.omniEnabled, !model.inProgress else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                guard let (captured, permit) = confirmation, captured == record, permit.current,
                      model.omniEnabled else { throw OmniSafety.stale }
                confirmation = nil
                if stop {
                    try sync.beginWrite(.editor)
                    defer { sync.endWrite() }
                    try model.awaitOperation.journal.change(record, to: nil)
                } else { try await model.awaitOperation.recover(record, permit: permit) }
                load()
            } catch { load(); problem = error.localizedDescription }
        }
    }
}
