import SwiftUI
import IsleCore
import IsleStorage

private enum PlanConsentUI {
    static let title = "计划授权", close = "返回", change = "修改选择", preview = "预览授权内容"
    static let confirm = "确认授权", publish = "授权此快照…", replace = "替换现有授权…"
    static let revoke = "撤回计划授权…", remove = "撤回计划授权", cancel = "取消"
    static let question = "允许此客户端访问预览中的内容？"
    static let warning = "任务标题和排期可能含有私人信息。客户端可能将内容发给模型，已发送的内容无法收回。替换授权会清除待审提案，保留已核准的本机草稿。"
    static let removeQuestion = "撤回该客户端的计划授权？"
    static let removeDetail = "停止访问本机计划快照并清除待审提案，保留本机草稿、知识库授权与原始任务。"
    static let note = "仅分享所选项目的当前快照。计划文件、客户端凭据或知识库授权变化后需重新授权。"
    static let privacy = "不提供文件夹路径、任务备注、关联文档或实际工时。计划授权与扩展开关独立，可在此单独撤回。"
    static let noProjects = "当前范围没有可授权的活动项目。"
    static let inactive = "尚未授权计划", stale = "快照已失效或不可读取，可撤回或替换。"
    static let saved = "已保存此客户端的计划授权。", removed = "已撤回此客户端的计划授权。"
    static let customer = "客户范围", all = "当前工作范围", select = "选择项目…"
    static let inspect = "查看已授权项目", inbox = "审核提案…"
    static let proposalWidth: CGFloat = 560, proposalHeight: CGFloat = 500
    static let status = "当前授权", choice = "新授权", previewTitle = "将提供给客户端的内容"
    static let separator = "、", open = "未完成", done = "已完成"
    static let gap: CGFloat = 12, small: CGFloat = 6, inset: CGFloat = 10
    static let maxLines = 2
    static let scopeWidth: CGFloat = 310, scopeHeight: CGFloat = 210

    static func name(_ right: MCPAccess.PlanGrant.Capability) -> String {
        switch right {
        case .tasks: "任务标题和状态"
        case .schedule: "计划日、时刻、任务截止时间和估时（需先授权任务标题和状态）"
        case .review: "项目完成数量与未完成数量"
        case .proposals: "提交提案草稿，需本机核准"
        }
    }

    static func list(_ rights: [MCPAccess.PlanGrant.Capability]) -> String {
        rights.map(name).joined(separator: separator)
    }

    static func summary(_ schedule: MCPAccess.PlanSchedule) -> String {
        var parts = [String]()
        if let day = schedule.plannedDay {
            parts.append("本机计划 " + day + (schedule.plannedTime.map { " " + $0 } ?? ""))
        }
        if let due = schedule.dueAt { parts.append("截止 " + due) }
        if let minutes = schedule.estimatedMinutes { parts.append("预计 \(minutes) 分钟") }
        return parts.joined(separator: separator)
    }
}

/// The review displays only fields in the actual export, grouped once even
/// for large plans. Local selection labels are never copied into the export.
struct MCPPlanReview: View {
    private typealias UI = PlanConsentUI
    let preview: MCPPlanAuthorization.Preview
    private let rows: [UUID: [MCPAccess.PlanExport.Row]]

    init(_ preview: MCPPlanAuthorization.Preview) {
        self.preview = preview
        rows = Dictionary(grouping: preview.export.tasks, by: \.project)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: UI.small) {
            Text(UI.previewTitle).font(.headline)
            Text(UI.list(preview.rights)).foregroundStyle(.secondary).font(.callout)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: UI.small) {
                    ForEach(preview.export.projects) { project in
                        Text(verbatim: project.title).font(.headline).textSelection(.enabled)
                        if let summary = project.summary {
                            Text("未完成 \(summary.open) 项，已完成 \(summary.completed) 项")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(rows[project.id] ?? []) { row in
                            HStack(alignment: .firstTextBaseline, spacing: UI.gap) {
                                Text(row.completed ? UI.done : UI.open).foregroundStyle(.secondary).fixedSize()
                                VStack(alignment: .leading, spacing: UI.small) {
                                    Text(verbatim: row.title).textSelection(.enabled)
                                    if let schedule = row.schedule {
                                        Text(verbatim: UI.summary(schedule)).font(.callout).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        Divider()
                    }
                }.padding(UI.inset)
            }.background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            Text(UI.warning).font(.callout).foregroundStyle(.secondary)
        }
    }
}

@MainActor
struct MCPPlanEditor: View {
    private typealias UI = PlanConsentUI
    private typealias Authorization = MCPPlanAuthorization
    private typealias Right = MCPAccess.PlanGrant.Capability
    @ObservedObject var model: Workspace
    let client: MCPAccess.Client
    var registry: MCPAccess.Registry? = nil
    let close: (String?) -> Void

    @UIState private var access: Authorization?
    @UIState private var scope: Authorization.Scope?
    @UIState private var choices = Authorization.Choices()
    @UIState private var preview: Authorization.Preview?
    @UIState private var customerID: UUID?
    @UIState private var selecting = false
    @UIState private var inspecting = false
    @UIState private var reviewing = false
    @UIState private var publishing = false
    @UIState private var removing = false
    @UIState private var loading = false
    @UIState private var action: Task<Void, Never>?
    @UIState private var issue: String?
    private var customers: [OmniSavedCustomer] { model.plans.preferences.savedCustomers ?? [] }
    private var busy: Bool { action != nil || loading }

    var body: some View {
        VStack(alignment: .leading, spacing: UI.gap) {
            HStack {
                Text(UI.title).font(.title2.weight(.semibold))
                Text(verbatim: client.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if preview == nil, access?.active?.capabilities.contains(.proposals) == true {
                    Button(UI.inbox) { reviewing = true }.disabled(busy)
                }
                if busy { ProgressView().controlSize(.small) }
            }
            if let preview {
                MCPPlanReview(preview)
            } else {
                settings
            }
            if let issue {
                Text(issue).foregroundStyle(.red).lineLimit(UI.maxLines).help(issue)
            }
            Divider()
            actions
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .interactiveDismissDisabled(action != nil)
        .task(id: customerID) { await load() }
        .onDisappear { action?.cancel() }
        .sheet(isPresented: $reviewing) {
            if let access {
                MCPProposalPane(model: model, home: model.files.home, access: access) { reviewing = false }
                    .padding(UI.inset)
                    .frame(width: UI.proposalWidth, height: UI.proposalHeight)
            }
        }
        .confirmationDialog(UI.question, isPresented: $publishing, titleVisibility: .visible) {
            Button(UI.confirm) { confirm() }
            Button(UI.cancel, role: .cancel) {}
        } message: { Text(UI.warning) }
        .confirmationDialog(UI.removeQuestion, isPresented: $removing, titleVisibility: .visible) {
            Button(UI.remove, role: .destructive) { revoke() }
            Button(UI.cancel, role: .cancel) {}
        } message: { Text(UI.removeDetail) }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: UI.gap) {
            Text(UI.status).font(.headline)
            if let active = access?.active {
                HStack(spacing: UI.gap) {
                    Button(UI.inspect) { inspecting = true }
                        .popover(isPresented: $inspecting) {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: UI.small) {
                                    ForEach(access?.activeProjects ?? []) { project in
                                        Text(verbatim: project.title)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(UI.inset)
                            }.frame(width: UI.scopeWidth, height: UI.scopeHeight)
                        }
                    Text("\(active.projects.count) 个项目 · \(UI.list(Right.allCases.filter(active.capabilities.contains)))")
                        .foregroundStyle(.secondary)
                }
            } else if let access {
                Text(access.slot.hasRecord ? UI.stale : UI.inactive).foregroundStyle(.secondary)
            }
            Divider()
            Text(UI.choice).font(.headline)
            if !customers.isEmpty {
                Picker(UI.customer, selection: $customerID) {
                    Text(UI.all).tag(UUID?.none)
                    ForEach(customers) { item in Text(verbatim: item.name).tag(Optional(item.id)) }
                }
            }
            HStack {
                Button(UI.select) { selecting = true }
                    .disabled(scope?.projection.options.isEmpty != false)
                    .popover(isPresented: $selecting) {
                        if let scope {
                            OmniFacetPopover(options: scope.projection.options, selected: $choices.projects,
                                             single: false, limit: MCPAccess.PlanGrant.maxProjects,
                                             close: { selecting = false })
                        }
                    }
                if scope?.projection.options.isEmpty == true {
                    Text(UI.noProjects).foregroundStyle(.secondary)
                } else {
                    Text("已选 \(choices.projects.count) / \(MCPAccess.PlanGrant.maxProjects) 个项目")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(Right.allCases, id: \.self) { right in
                Toggle(UI.name(right), isOn: Binding(
                    get: { choices.rights.contains(right) },
                    set: { choices.set(right, enabled: $0) }
                )).toggleStyle(.checkbox)
                    .disabled(scope == nil || (right == .schedule && !choices.rights.contains(.tasks)))
            }
            Spacer(minLength: .zero)
            Text(UI.note).font(.callout).foregroundStyle(.secondary)
            Text(UI.privacy).font(.callout).foregroundStyle(.secondary)
        }.disabled(busy)
    }

    private var actions: some View {
        HStack(spacing: UI.gap) {
            if preview == nil && access?.slot.hasRecord == true {
                Button(UI.revoke, role: .destructive) { removing = true }.disabled(busy)
            }
            Spacer()
            Button(preview == nil ? UI.close : UI.change) {
                if preview != nil { preview = nil; issue = nil }
                else { close(nil) }
            }.keyboardShortcut(.cancelAction).disabled(action != nil)
            if preview != nil {
                Button(access?.slot.hasRecord == true ? UI.replace : UI.publish) { publishing = true }
                    .themedPrimary().disabled(busy)
            } else {
                Button(UI.preview) { inspect() }.keyboardShortcut(.defaultAction).themedPrimary()
                    .disabled(busy || !choices.ready || scope == nil)
            }
        }
    }

    private func load() async {
        loading = true
        access = nil
        issue = nil
        scope = nil
        choices = .init()
        preview = nil
        let customer = customerID
        defer { if !Task.isCancelled { loading = false } }
        do {
            let selected = client, override = registry, home = model.files.home
            let current = try await Task.detached(priority: .userInitiated) {
                try Authorization.load(client: selected, registry: override ?? MCPAccess.registry(), home: home)
            }.value
            try Task.checkCancellation()
            guard customer == customerID else { return }
            access = current
            let value = try await current.prepare(in: model, customerID: customer)
            try Task.checkCancellation()
            if customer == customerID { scope = value }
        } catch {
            if !Task.isCancelled && customer == customerID { issue = error.localizedDescription }
        }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        issue = nil
        action = Task {
            defer { action = nil }
            do { try await work() }
            catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }

    private func inspect() {
        guard let scope, scope.customer?.id == customerID, preview == nil else { return }
        let chosen = choices
        perform {
            try scope.check(model)
            let job = Task.detached(priority: .userInitiated) { try scope.preview(chosen) }
            let result = try await withTaskCancellationHandler(operation: { try await job.value },
                                                               onCancel: { job.cancel() })
            try Task.checkCancellation()
            try scope.check(model)
            guard choices == chosen, scope.customer?.id == customerID else { throw Authorization.stale }
            preview = result
        }
    }

    private func confirm() {
        guard let preview else { return }
        perform {
            try await preview.confirm(in: model)
            close(UI.saved)
        }
    }

    private func revoke() {
        guard let access else { return }
        perform {
            try await Task.detached(priority: .userInitiated) { try access.revoke() }.value
            close(UI.removed)
        }
    }
}
