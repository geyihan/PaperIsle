import SwiftUI
import OSLog
import IsleCore
import IsleStorage

/// The submitted text stays immutable for the final comparison in consumeNote.
/// An empty verified list and a failed verification have different meanings.
struct MCPNoteReview: Sendable {
    let proposal: MCPAccess.NoteProposal
    var title: String
    var body: String
    private(set) var citations: [MCPAccess.ProposalCitation]?

    init(_ proposal: MCPAccess.NoteProposal) {
        self.proposal = proposal
        title = proposal.title
        body = proposal.body
    }

    var dirty: Bool {
        !title.utf8.elementsEqual(proposal.title.utf8) || !body.utf8.elementsEqual(proposal.body.utf8)
    }

    var valid: Bool {
        (try? MCPAccess.NoteProposal.validate(title: title, body: body)) != nil
    }

    var canApprove: Bool { citations != nil && valid }

    mutating func verify(_ resolved: [MCPAccess.ProposalCitation]) throws {
        citations = nil
        guard resolved.map(\.source) == (proposal.sources ?? []) else { throw DraftPolicy.changed }
        citations = resolved
    }

    mutating func invalidate() { citations = nil }
}

@MainActor
struct MCPNotePane: View {
    private enum UI {
        static let title = "笔记提案", library = "知识库", back = "返回", cancel = "取消", refresh = "刷新"
        static let enable = "允许提交笔记提案", revoke = "撤回提案权限", reject = "拒绝提案"
        static let approve = "核准并保存草稿", discard = "放弃修改", retry = "重新核验"
        static let access = "每个知识库单独授权，默认关闭。仅允许提交待审文本，客户端无法直接写入知识库或读取本机草稿。"
        static let noGrants = "请先在「授权管理」中为此客户端设置知识库读取范围。"
        static let disabled = "此库尚未开启笔记提案。"
        static let damaged = "提案记录损坏。请撤回此库的提案权限，清除损坏记录后重新开启。"
        static let empty = "暂无待审笔记提案"
        static let full = "本次授权的提交次数已用完。处理待审提案后，撤回并重新开启可恢复提交。"
        static func received(_ count: Int) -> String {
            "已收 \(count) / \(MCPAccess.NoteState.capacity) 条，含已处理提案"
        }
        static let submitted = "客户端提供的内容仅以纯文本显示。请核对其中的指令和链接。"
        static let titleField = "笔记标题", bodyField = "笔记正文"
        static let destination = "核准后保存到本机草稿箱，可在草稿箱中另存为新笔记。"
        static let append = "纸屿会在正文末尾附加已核验的来源链接。"
        static let invalid = "请输入有效的单行标题和正文。标题最多 \(MCPAccess.NoteProposal.titleLimit) 字，正文最多 \(MCPAccess.NoteProposal.bodyLimit) 字、\(MCPAccess.NoteProposal.bodyBytes) 字节。"
        static let unverified = "暂时无法核验知识库或关联来源。可重新核验或拒绝提案。"
        static let remove = "撤回会清除该库的所有待审笔记提案和提交回执。已保存的本机草稿会保留。"
        static let consent = "仅允许该客户端向本机待审列表提交笔记提案。来源可引用该客户端已有权读取的其他知识库资料。变更读取授权后待审提案将失效。"
        static let loseChanges = "放弃本次修改并返回列表，原提案仍待审核。"
        static let rejectDetail = "将移除此条待审提案及本次修改，已保存的草稿会保留。此操作无法撤销。"
        static let approved = "已保存到本机草稿箱，可另存为新笔记。"
        static let rejected = "已拒绝提案。"
        static let failed = "操作未完成，请刷新后核对授权、提案和本机草稿。"
        static let gap: CGFloat = 12, inset: CGFloat = 8
        static let single = 1, detail = 2
        static func scope(_ grant: MCPAccess.Grant) -> String {
            grant.folderIDs.map { "已授权 \($0.count) 个文件夹" } ?? "已授权整库读取"
        }
        static func detail(client: String, library: String, path: String, enabled: Bool) -> String {
            "\(client) · \(library)\n\(path)\n\(enabled ? consent : remove)"
        }
        static func source(library: String, title: String) -> String { "\(library) · \(title)" }
    }

    private enum Operation: String { case refresh, verify, configure, reject, approve }

    private enum Decision {
        case change(MCPAccess.Grant, MCPAccess.NoteState, enabled: Bool)
        case reject(MCPAccess.NoteProposal)
        case discard

        var title: String {
            switch self {
            case .change(_, _, let enabled): return enabled ? UI.enable : UI.revoke
            case .reject: return UI.reject
            case .discard: return UI.discard
            }
        }

        var role: ButtonRole? {
            if case .change(_, _, true) = self { return nil }
            return .destructive
        }
    }

    @ObservedObject var model: Workspace
    let client: MCPAccess.Client
    var registry: MCPAccess.Registry? = nil
    let close: () -> Void

    @UIState private var library: UUID?
    @UIState private var state: MCPAccess.NoteState?
    @UIState private var review: MCPNoteReview?
    @UIState private var decision: Decision?
    @UIState private var action: Task<Void, Never>?
    @UIState private var issue: String?
    @UIState private var message: String?
    private var grant: MCPAccess.Grant? {
        guard let library else { return client.grants.first }
        return client.grants.first { $0.id == library }
    }
    private var busy: Bool { action != nil }
    private var protecting: Bool { busy || review != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: UI.gap) {
            HStack {
                Text(UI.title).font(.title2.weight(.semibold))
                Text(verbatim: client.name).lineLimit(UI.single).truncationMode(.middle)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
            }
            if let grant {
                scope(grant)
                if let binding = Binding($review) {
                    editor(binding)
                } else {
                    inbox(grant)
                }
            } else {
                Text(UI.noGrants).foregroundStyle(.secondary)
                Spacer()
            }
            if let issue {
                Text(verbatim: issue).foregroundStyle(.red).lineLimit(UI.detail).help(Text(verbatim: issue))
            }
            if let message {
                Text(message).foregroundStyle(.secondary)
            }
            Divider()
            actions
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(busy)
        .interactiveDismissDisabled(protecting)
        .onAppear { if let grant, review == nil { refresh(grant) } }
        .onChange(of: protecting, initial: true) { _, value in model.mcpReviewPending = value }
        .onDisappear {
            action?.cancel()
            model.mcpReviewPending = false
        }
        .confirmationDialog(decision?.title ?? UI.title, isPresented: Binding(
            get: { decision != nil }, set: { if !$0 { decision = nil } }
        ), titleVisibility: .visible, presenting: decision) { choice in
            Button(choice.title, role: choice.role) { confirm(choice) }
            Button(UI.cancel, role: .cancel) {}
        } message: { choice in
            switch choice {
            case .change(let selected, _, let enabled):
                Text(verbatim: UI.detail(client: client.name, library: name(selected),
                                         path: selected.url.path, enabled: enabled))
            case .reject: Text(UI.rejectDetail)
            case .discard: Text(UI.loseChanges)
            }
        }
    }

    private func name(_ grant: MCPAccess.Grant) -> String {
        model.shelves.first { grant.matches($0.library) }?.displayName ?? grant.url.lastPathComponent
    }

    private func scope(_ current: MCPAccess.Grant) -> some View {
        HStack(spacing: UI.gap) {
            Picker(UI.library, selection: Binding(get: { current.id }, set: { id in
                if let target = client.grants.first(where: { $0.id == id }), target.id != current.id {
                    refresh(target)
                }
            })) {
                ForEach(client.grants) { item in Text(verbatim: name(item)).tag(item.id) }
            }
            .disabled(review != nil)
            .help(Text(verbatim: current.url.path))
            Text(UI.scope(current)).foregroundStyle(.secondary).fixedSize()
            if review == nil, let state {
                if state.generation != nil || state.damaged {
                    Button(UI.revoke, role: .destructive) { decision = .change(current, state, enabled: false) }
                } else {
                    Button(UI.enable) { decision = .change(current, state, enabled: true) }
                }
            }
        }
    }

    @ViewBuilder private func inbox(_ current: MCPAccess.Grant) -> some View {
        Text(UI.access).font(.callout).foregroundStyle(.secondary)
        if let state, state.generation != nil {
            Text(state.received >= MCPAccess.NoteState.capacity ? UI.full : UI.received(state.received))
                .font(.callout).foregroundStyle(.secondary)
        }
        if let state, !state.damaged, let generation = state.generation, !state.proposals.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: UI.inset) {
                    ForEach(state.proposals) { proposal in
                        Button { inspect(proposal) } label: {
                            MCPNoteLabel(title: proposal.title, excerpt: String(proposal.body.prefix(Policy.excerptLength)),
                                         count: proposal.sources?.count ?? .zero)
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        .disabled(proposal.library != current.id || proposal.grant != generation)
                        Divider()
                    }
                }.padding(UI.inset)
            }
        } else if let state {
            Text(state.damaged ? UI.damaged : (state.generation == nil ? UI.disabled : UI.empty))
                .foregroundStyle(state.damaged ? Color.red : Ink.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Spacer()
        }
    }

    @ViewBuilder private func editor(_ draft: Binding<MCPNoteReview>) -> some View {
        Text(UI.submitted).font(.callout).foregroundStyle(.secondary)
        TextField(UI.titleField, text: draft.title)
        TextEditor(text: draft.body)
            .accessibilityLabel(UI.bodyField)
            .scrollContentBackground(.hidden)
            .padding(UI.inset)
            .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .overlay(RoundedRectangle(cornerRadius: ControlLayout.radius).stroke(Ink.edge))
        if let citations = draft.wrappedValue.citations, !citations.isEmpty {
            MCPNoteSources(names: citations.map { citation in
                guard let origin = client.grants.first(where: { $0.id == citation.source.library }) else {
                    return citation.title
                }
                return UI.source(library: name(origin), title: citation.title)
            }).fixedSize(horizontal: false, vertical: true)
        }
        if !draft.wrappedValue.valid {
            Text(UI.invalid).font(.callout).foregroundStyle(.red)
        } else if let citations = draft.wrappedValue.citations {
            Text(citations.isEmpty ? UI.destination : UI.append + UI.destination)
                .font(.callout).foregroundStyle(.secondary)
        } else if !busy {
            Text(UI.unverified).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var actions: some View {
        HStack(spacing: UI.gap) {
            Button(UI.back) {
                if review?.dirty == true { decision = .discard }
                else if review != nil { leaveReview() }
                else { close() }
            }.keyboardShortcut(.cancelAction)
            Spacer()
            if let review {
                Button(UI.reject, role: .destructive) { decision = .reject(review.proposal) }
                if review.citations == nil {
                    Button(UI.retry) { inspect(review.proposal) }
                }
                Button(UI.approve) { approve() }
                    .themedPrimary()
                    .disabled(!review.canApprove || model.inProgress)
            } else if let grant {
                Button(UI.refresh) { refresh(grant) }
            }
        }
    }

    private func leaveReview() {
        review = nil
        issue = nil
    }

    private func perform(_ operation: Operation, _ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        issue = nil
        message = nil
        action = Task {
            defer { action = nil }
            do {
                try Task.checkCancellation()
                try await work()
            } catch {
                guard !Task.isCancelled else { return }
                Desktop.log.error("MCP note review operation failed stage=\(operation.rawValue, privacy: .public)")
                issue = (error as? Problem)?.message ?? UI.failed
            }
        }
    }

    private func background<T: Sendable>(
        _ operation: @escaping @Sendable (MCPAccess.Registry, MCPAccess.Client) throws -> T
    ) async throws -> T {
        let home = model.files.home, selected = client, override = registry
        let job = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let checked = try override ?? MCPAccess.registry()
            try checked.checkPlanHome(home)
            return try operation(checked, selected)
        }
        let result = try await withTaskCancellationHandler(operation: { try await job.value },
                                                           onCancel: { job.cancel() })
        try Task.checkCancellation()
        return result
    }

    private func refresh(_ target: MCPAccess.Grant) {
        guard review == nil else { return }
        perform(.refresh) { try await load(target.id) }
    }

    private func load(_ id: UUID) async throws {
        library = id
        state = nil
        state = try await background { try $0.noteState(for: $1, library: id) }
    }

    private func inspect(_ proposal: MCPAccess.NoteProposal) {
        guard grant?.id == proposal.library, state?.generation == proposal.grant,
              state?.proposals.contains(proposal) == true, review == nil || review?.proposal == proposal else { return }
        perform(.verify) {
            if review == nil { review = MCPNoteReview(proposal) }
            let sources = try await background { try $0.noteCitations(for: $1, proposal: proposal) }
            try review?.verify(sources)
        }
    }

    private func confirm(_ choice: Decision) {
        switch choice {
        case .discard: leaveReview()
        case .change(let selected, let previous, let enabled):
            guard grant == selected, state == previous, review == nil else { return }
            perform(.configure) {
                state = nil
                try await background {
                    try $0.configureNotes(for: $1, library: selected.id, replacing: previous, enabled: enabled)
                }
                try await load(selected.id)
            }
        case .reject(let proposal):
            guard proposal == review?.proposal else { return }
            perform(.reject) {
                review?.invalidate()
                try await background { try $0.consumeNote(proposal, for: $1, approving: nil) { _ in } }
                leaveReview()
                message = UI.rejected
                try await load(proposal.library)
            }
        }
    }

    private func approve() {
        guard let edited = review, let citations = edited.citations, edited.valid, !model.inProgress else { return }
        perform(.approve) {
            review?.invalidate()
            let checked = try await background { registry, _ in registry }
            try await model.approveNote(edited.proposal, title: edited.title, body: edited.body,
                                        citations: citations, client: client, registry: checked)
            leaveReview()
            message = UI.approved
            try await load(edited.proposal.library)
        }
    }
}
