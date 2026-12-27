import SwiftUI
import IsleCore
import IsleStorage

@MainActor
struct MCPProposalPane: View {
    private enum UI {
        static let inbox = "审核提案", drafts = "本机提案草稿", empty = "暂无内容"
        static let hint = "以下内容由客户端提供。核准仅保存为本机草稿，不执行指令、不写入任务，也不向客户端返回处理结果。"
        static let local = "草稿仅保存在此 Mac。移除客户端或撤回授权后仍可在这里编辑和删除。"
        static let back = "返回", refresh = "刷新", save = "保存修改", accept = "核准并保存草稿"
        static let reject = "拒绝提案", remove = "删除草稿", cancel = "取消"
        static let confirm = "此操作无法撤销。", failed = "操作未完成，请刷新后核对提案和本机草稿。"
        static let invalid = "请输入有效的单行标题。"
        static let spacing: CGFloat = 12
        static let lines = 2
    }

    private enum Row: Identifiable, Sendable {
        case pending(MCPAccess.PlanProposal)
        case draft(MCPProposalDrafts.Draft)

        var id: UUID {
            switch self {
            case .pending(let item): item.id
            case .draft(let item): item.id
            }
        }

        var title: String {
            switch self {
            case .pending(let item): item.title
            case .draft(let item): item.title
            }
        }
    }

    let home: URL
    let access: MCPPlanAuthorization?
    let close: () -> Void
    @UIState private var rows: [Row] = []
    @UIState private var selected: Row?
    @UIState private var title = ""
    @UIState private var issue: String?
    @UIState private var removing = false
    @UIState private var busy = false

    private var discard: String { access == nil ? UI.remove : UI.reject }

    var body: some View {
        VStack(alignment: .leading, spacing: UI.spacing) {
            HStack {
                Text(access == nil ? UI.drafts : UI.inbox).font(.title2.bold())
                if let access { Text(verbatim: access.client.name).lineLimit(1) }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            Text(access == nil ? UI.local : UI.hint).font(.callout).foregroundStyle(.secondary)
            ScrollView {
                if let selected {
                    VStack(alignment: .leading, spacing: UI.spacing) {
                        label(selected, expanded: true)
                        TextField(MCPProposalDrafts.Rule.field, text: $title)
                        if !valid { Text(UI.invalid).foregroundStyle(.red) }
                    }.padding(UI.spacing)
                } else if rows.isEmpty && !busy && issue == nil {
                    Text(UI.empty).foregroundStyle(.secondary).padding()
                } else {
                    LazyVStack(alignment: .leading, spacing: UI.spacing) {
                        ForEach(rows) { row in
                            Button {
                                title = row.title
                                selected = row
                            } label: { label(row, expanded: false) }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }.padding(UI.spacing)
                }
            }
            if let issue { Text(issue).foregroundStyle(.red) }
            Divider()
            HStack {
                Button(UI.back) {
                    if selected == nil { close() } else { selected = nil; issue = nil }
                }.keyboardShortcut(.cancelAction)
                Spacer()
                if let selected {
                    Button(discard, role: .destructive) { removing = true }
                    Button(access == nil ? UI.save : UI.accept) { run(selected, saving: true) }
                        .disabled(!valid)
                } else {
                    Button(UI.refresh) { run() }
                }
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .onAppear { run() }
        .confirmationDialog(discard, isPresented: $removing, titleVisibility: .visible) {
            Button(discard, role: .destructive) { if let selected { run(selected) } }
            Button(UI.cancel, role: .cancel) {}
        } message: { Text(UI.confirm) }
    }

    private var valid: Bool { (try? MCPProposalDrafts.validate(title)) != nil }

    private func label(_ row: Row, expanded: Bool) -> some View {
        VStack(alignment: .leading) {
            if case .pending(let item) = row,
               let project = access?.activeProjects.first(where: { $0.id == item.project }) {
                Text(verbatim: project.title).font(.headline)
            }
            Text(verbatim: row.title).lineLimit(expanded ? nil : UI.lines)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func run(_ row: Row? = nil, saving: Bool = false) {
        guard !busy else { return }
        busy = true
        issue = nil
        let replacement = saving ? title : nil
        let job = Task.detached(priority: .userInitiated) { [home, access] () throws -> [Row] in
            switch row {
            case .pending(let item):
                guard let access else { throw MCPPlanAuthorization.stale }
                try access.decide(item, action: replacement.map(MCPPlanAuthorization.Decision.approve) ?? .reject,
                                  home: home)
            case .draft(let draft):
                try MCPProposalDrafts.change(draft, title: replacement, home: home)
            case nil: break
            }
            if let access { return try access.pending(home: home).map(Row.pending) }
            return try MCPProposalDrafts.load(home: home).map(Row.draft)
        }
        Task {
            defer { busy = false }
            do {
                rows = try await job.value
                selected = nil
                title = ""
            } catch {
                if case nil = row { rows.removeAll() }
                issue = (error as? Problem)?.localizedDescription ?? UI.failed
            }
        }
    }
}
