import SwiftUI
import OSLog
import IsleCore
import IsleStorage

@MainActor
struct MCPPanel: View {
    static let menu = "MCP 访问…"
    static let pendingReview = "请先完成提案审核或放弃编辑，再退出纸屿。"

    enum Page: CaseIterable {
        case connect, access, activity
    }

    private enum Layout {
        static let width: CGFloat = 828, height: CGFloat = 606
        static let inset: CGFloat = 20, gap: CGFloat = 12, small: CGFloat = 5
        static let rowPadding: CGFloat = 8, radius: CGFloat = 6
        static let detailLines = 2
        static let folder = "folder", granted = "checkmark.circle.fill", missingSymbol = "externaldrive.badge.exclamationmark"
        static let header = "MCP 访问"
        static let disclosure = "下方是无凭据模板，只能发现工具。读取资料需生成专属配置，粘贴到个人设置后重启客户端。"
        static let accessDisclosure = "更改当前客户端的知识库范围会使计划快照和待审提案失效。客户端可能将内容发给模型。"
        static let unavailableInstall = "标准位置未找到可用服务。请将完整的「\(MCPConnection.applicationName)」放入系统「应用程序」文件夹后重新检测。"
        static let detect = "检测标准路径"
        static let noGrants = "尚未授权知识库。计划授权单独管理。"
        static let plans = "计划授权…", accessTitle = "授权管理"
        static let notes = "笔记提案…"
        static let grantedNote = "每份专属配置代表一个客户端，请勿共用。"
        static let configure = "设置范围…", edit = "修改范围…", revoke = "撤回授权…"
        static let invalid = "文件夹已失效 · 暂停读取", inactive = "未授权"
        static let allowAll = "允许整库只读访问", allowFolders = "允许读取所选文件夹"
        static let allowNote = "范围包含子目录、今后新建或移入的文档、标签、属性、附件名和可提取的原文。客户端已收到的内容无法收回。"
        static let previewsOn = "允许读取文字和图片预览。客户端可能将图片发送给模型，不提供原图文件。"
        static let previewsOff = "只允许读取文字，图片预览关闭。"
        static let images = "文字和图片预览", textOnly = "仅文字"
        static let noPrivate = "不提供草稿、历史、私人摘录、OCR 缓存或附件文件本身。"
        static let activity = "本机仅记录工具、客户端标识、时间和处理结果。允许记录代表授权判断，不代表客户端已收到内容。"
        static let create = "新建客户端"
        static let rotate = "换发并复制"
        static let createCopy = "新建并复制"
        static let name = "客户端名称"
        static let copied = "请在 \(MCPPrivateClipboard.lifetimeSeconds) 秒内粘贴到个人设置，再重启客户端。超时或正常退出时清除本次复制。"
        static let empty = "请先在「连接客户端」中创建独立配置。"
        static let missing = "客户端已变更，请重新选择。"
        static let old = "旧共享授权已停用"
        static let migrate = "转入旧授权…"
        static let failed = "暂时无法读取授权。可刷新重试，或撤回全部授权。"
        static let drafts = "提案草稿…"
        static let unavailable = "无法检测服务，已保留当前授权。"
    }

    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var catalog: MCPAccess.Catalog?
    @UIState private var selectedID: UUID?
    @UIState private var rotateID: UUID?
    @UIState private var newName = ""
    @UIState private var decision: MCPClientDecision?
    @UIState private var review: MCPClientDecision?
    @UIState private var events: [MCPAudit.Event] = []
    @UIState private var filterID: UUID?
    private var clients: [MCPAccess.Client] { catalog?.clients ?? [] }
    private var current: MCPAccess.Client? { clients.first { $0.id == selectedID } }
    private var grants: [MCPAccess.Grant]? { current?.grants }
    @UIState private var pending: MCPPermission?
    @UIState private var editor: MCPRangeDraft?
    @UIState private var showingDrafts = false
    @UIState private var planClient: MCPAccess.Client?
    @UIState private var noteClient: MCPAccess.Client?
    @UIState private var page: Page
    @UIState private var selection: MCPClientSelection
    @UIState private var issue: String?
    @UIState private var message: String?
    @UIState private var working = false
    @UIState private var broken = false
    @UIState private var checking = false
    @UIState private var service: String?
    private let connection: Result<MCPConnection, Error>

    init(model: Workspace, connection: Result<MCPConnection, Error> = Result { try MCPConnection.standard() },
         page: Page = .connect, selection: MCPClientSelection = .init()) {
        _page = UIState(initialValue: page)
        _selection = UIState(initialValue: selection)
        self.model = model
        self.connection = connection
    }

    private var inventory: MCPInventory { MCPInventory(shelves: model.shelves, grants: grants ?? []) }
    private var busy: Bool { working || checking || model.inProgress }
    private var hint: String {
        return grants?.isEmpty == true ? Layout.noGrants : Layout.grantedNote
    }

    var body: some View {
        VStack(spacing: .zero) {
            if let review, case .transfer(_, let shelf, let grant) = review {
                transferReview(review, shelf, grant)
            } else if showingDrafts {
                MCPProposalPane(model: model, home: model.files.home, access: nil) { showingDrafts = false }
            } else if let noteClient {
                MCPNotePane(model: model, client: noteClient) { self.noteClient = nil }
            } else if let planClient {
                MCPPlanEditor(model: model, client: planClient) { result in
                    self.planClient = nil
                    message = result
                    issue = nil
                }
            } else if let editor {
                MCPRangeEditor(editor, cancel: { self.editor = nil }, confirm: { pending = $0 })
            } else {
                content
            }
        }
        .padding(Layout.inset)
        .frame(width: Layout.width, height: Layout.height)
        .disabled(busy)
        .interactiveDismissDisabled(busy || model.mcpReviewPending)
        .task { await reload() }
        .alert(decision?.title ?? Layout.header, isPresented: Binding(
            get: { decision != nil }, set: { if !$0 { decision = nil } }
        ), presenting: decision) { action in
            Button(action.button, role: action.role) { manage(action) }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(action.detail)
        }
        .confirmationDialog(prompt, isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { action in
            switch action {
            case .allow(_, let roots, _, _):
                Button(roots == nil ? Layout.allowAll : Layout.allowFolders) { apply(action) }
            case .revoke: Button("撤回授权", role: .destructive) { apply(action) }
            case .revokeAll: Button("撤回全部授权", role: .destructive) { apply(action) }
            }
            Button("取消", role: .cancel) {}
        } message: { action in
            if case .allow(_, _, let previews, _) = action {
                Text((previews ? Layout.previewsOn : Layout.previewsOff) + Layout.allowNote + MCPClientDecision.invalidation)
            } else {
                Text("文档和原件保持不变。客户端已经收到的内容无法收回。" + MCPClientDecision.invalidation)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack(spacing: Layout.gap) {
                Text(Layout.header).font(.title2.weight(.semibold))
                Picker("管理", selection: $page) {
                    Text("连接客户端").tag(Page.connect)
                    Text(Layout.accessTitle).tag(Page.access)
                    Text("访问记录").tag(Page.activity)
                }.navigationSegments().fixedSize()
                    .onChange(of: page) { _, value in
                        if value == .activity { refresh() }
                        else if value == .connect { message = nil }
                    }
                Spacer()
                if page == .connect, let service { Text(service).font(.callout).foregroundStyle(.secondary) }
                if page != .connect {
                    IconButton("arrow.clockwise", "刷新本机授权") { refresh() }
                } else if case .success(let config) = connection {
                    Button(Layout.detect) { check(config) }
                }
            }
            Text(page == .connect ? Layout.disclosure : (page == .access ? Layout.accessDisclosure : Layout.activity))
                .foregroundStyle(.secondary).font(.callout)
            switch page {
            case .connect:
                switch connection {
                case .failure(let error):
                    Text(error.localizedDescription).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .success(let config):
                    connectionControls
                    MCPClientSetup(connection: config, selection: $selection) { notice, failure in
                        message = notice
                        if !broken { issue = failure }
                    }
                }
            case .activity:
                activity
            case .access:
                accessControls
                libraries
                HStack {
                    Text(Layout.noPrivate).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button(Layout.drafts) { showingDrafts = true }
                    Button("撤回全部…", role: .destructive) { pending = .revokeAll }
                        .disabled(!broken && clients.isEmpty && catalog?.pending.isEmpty != false)
                }
            }
            Divider()
            HStack(spacing: Layout.gap) {
                if working || checking { ProgressView().controlSize(.small) }
                if let issue {
                    Text(issue).foregroundStyle(.red).lineLimit(Layout.detailLines).help(issue)
                } else {
                    Text(message ?? hint)
                        .foregroundStyle(.secondary).lineLimit(Layout.detailLines)
                }
                Spacer()
                if page == .connect {
                    Button("管理本机授权…") { page = .access }.fixedSize()
                }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).fixedSize()
            }.font(.callout)
        }
    }

    private func clientChoices() -> some View {
        ForEach(clients) { client in Text(client.name).tag(Optional(client.id)) }
    }

    private var connectionControls: some View {
        HStack(spacing: Layout.gap) {
            Picker("配置", selection: $rotateID) {
                Text(Layout.create).tag(UUID?.none)
                clientChoices()
            }.fixedSize()
            if rotateID == nil {
                TextField(selection.client.rawValue, text: $newName)
                    .accessibilityLabel(Layout.name)
                    .onChange(of: newName) { _, value in
                        if value.count > MCPAccess.nameLimit { newName = String(value.prefix(MCPAccess.nameLimit)) }
                    }
            }
            Spacer(minLength: .zero)
            let action = rotateID == nil ? Layout.createCopy : Layout.rotate
            Button(action + " " + selection.privateRecipe.label + "…") {
                let old = clients.first { $0.id == rotateID }
                guard rotateID == nil || old != nil else { issue = Layout.missing; return }
                let name = old?.name ?? (newName.clean.isEmpty ? selection.client.rawValue : newName.clean)
                decision = .issue(name, selection, old)
            }.themedPrimary().disabled(broken || catalog == nil)
        }
    }

    private var accessControls: some View {
        HStack(spacing: Layout.gap) {
            if !clients.isEmpty {
                Picker("客户端", selection: $selectedID) {
                    if current == nil { Text("选择客户端").tag(UUID?.none) }
                    clientChoices()
                }.frame(maxWidth: .infinity)
                if let current {
                    Button(Layout.plans) { planClient = current }
                    Button(Layout.notes) { noteClient = current }
                    Button("移除客户端…", role: .destructive) { decision = .remove(current) }
                }
            } else {
                Button("连接客户端") { page = .connect }
            }
            if let count = catalog?.pending.count, count > 0 {
                Text("\(Layout.old) · \(count)").font(.callout).foregroundStyle(.secondary)
                Button("清除旧授权…") { decision = .discard }
            }
        }
    }

    private var activity: some View {
        let visible = events.filter { filterID == nil || $0.clientID == filterID }
        return VStack(alignment: .leading, spacing: Layout.gap) {
            Picker("客户端", selection: $filterID) {
                Text("全部客户端").tag(UUID?.none)
                clientChoices()
            }.fixedSize()
            ActivityHistoryList(rows: visible.map { $0.displayRow(clients: clients) })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var prompt: String {
        switch pending {
        case .allow(let shelf, let roots, _, _):
            if let roots { return "允许「\(current?.name ?? Layout.missing)」读取「\(shelf.displayName)」中选定的 \(roots.count) 个文件夹？" }
            return "允许「\(current?.name ?? Layout.missing)」读取整个「\(shelf.displayName)」？"
        case .revoke: return "撤回「\(current?.name ?? Layout.missing)」对该库的访问权限？"
        case .revokeAll: return "移除所有客户端、凭据和待转入的旧授权？"
        case nil: return Layout.header
        }
    }

    private var libraries: some View {
        let list = inventory
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: .zero) {
                if broken {
                    Text(Layout.failed).padding(Layout.gap)
                } else if catalog == nil {
                    Text("正在读取本机授权…").padding(Layout.gap)
                } else if current == nil {
                    Text(clients.isEmpty ? Layout.empty : Layout.missing).padding(Layout.gap)
                } else if list.shelves.isEmpty && list.detached.isEmpty {
                    Text("没有可授权的知识库。挂载后可在这里授权。").padding(Layout.gap)
                } else {
                    ForEach(list.shelves) { shelf in
                        let grant = list.grant(for: shelf)
                        let invalid = grant != nil && !list.allowed(shelf)
                        if let current, grant == nil,
                           let old = catalog?.pending.first(where: { $0.matches(shelf.library) }) {
                            let valid = MCPInventory(shelves: [shelf], grants: [old]).allowed(shelf)
                            HStack {
                                Text(shelf.displayName + " · " + detail(shelf, grant: old, invalid: !valid))
                                    .lineLimit(1).font(.callout)
                                Spacer()
                                Button(Layout.migrate) { review = .transfer(current, shelf, old) }.disabled(!valid)
                            }.padding(Layout.rowPadding)
                        }
                        row(name: shelf.displayName, path: shelf.library.root.path,
                            detail: detail(shelf, grant: grant, invalid: invalid),
                            granted: grant != nil, missing: invalid, edit: {
                                editor = MCPRangeDraft(shelf: shelf, previous: grant, index: model.indexes[shelf.id])
                            }) {
                            pending = .revoke(shelf.id)
                        }
                    }
                    ForEach(list.detached) { grant in
                        row(name: grant.url.lastPathComponent, path: grant.url.path,
                            detail: "未连接或库已改变 · " + contentLabel(grant), granted: true, missing: true) {
                            pending = .revoke(grant.id)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Ink.sheet, in: RoundedRectangle(cornerRadius: Layout.radius))
        .overlay(RoundedRectangle(cornerRadius: Layout.radius).stroke(Ink.edge))
    }

    private func transferReview(_ action: MCPClientDecision, _ shelf: Shelf, _ grant: MCPAccess.Grant) -> some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            Text(action.title).font(.title2.weight(.semibold))
            Text(shelf.library.root.path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                .help(shelf.library.root.path)
            Text(action.detail)
            if let roots = grant.folderIDs {
                let index = LibraryIndex(shelf.library)
                List(shelf.library.folders.filter { roots.contains($0.id) }) { folder in
                    Text(index.compactPath(to: folder.id, limit: index.byID.count))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: .zero)
            HStack {
                Spacer()
                Button("取消") { review = nil }.keyboardShortcut(.cancelAction)
                Button(action.button) {
                    review = nil
                    manage(action)
                }.themedPrimary()
            }
        }
    }

    private func contentLabel(_ grant: MCPAccess.Grant) -> String {
        grant.imagePreviews ? Layout.images : Layout.textOnly
    }

    private func detail(_ shelf: Shelf, grant: MCPAccess.Grant?, invalid: Bool) -> String {
        let prefix = "\(shelf.mode.label) · 全库 \(shelf.library.documents.count) 篇 · "
        guard let grant else { return prefix + Layout.inactive }
        let scope = grant.folderIDs.map { "已选 \($0.count) 个文件夹" } ?? MCPRangeDraft.Mode.all.rawValue
        return prefix + (invalid ? Layout.invalid : scope) + " · " + contentLabel(grant)
    }

    private func row(name: String, path: String, detail: String, granted: Bool,
                     missing: Bool, edit: (() -> Void)? = nil, revoke: @escaping () -> Void) -> some View {
        VStack(spacing: .zero) {
            HStack(spacing: Layout.gap) {
                Image(systemName: missing ? Layout.missingSymbol : (granted ? Layout.granted : Layout.folder))
                    .foregroundStyle(missing ? Color.orange : (granted ? Ink.accent : Ink.secondary))
                VStack(alignment: .leading, spacing: Layout.small) {
                    HStack {
                        Text(name).font(.body.weight(.medium)).lineLimit(1)
                        Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                    Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle).help(path)
                }
                Spacer(minLength: .zero)
                if let edit {
                    Button(granted ? Layout.edit : Layout.configure, action: edit).fixedSize()
                }
                if granted { Button(Layout.revoke, action: revoke).fixedSize() }
            }.padding(.vertical, Layout.rowPadding).padding(.horizontal, Layout.gap)
            Divider()
        }
    }

    private func refresh() {
        guard !busy else { return }
        message = nil
        Task { await reload() }
    }

    private func reload() async {
        guard !working else { return }
        working = true
        defer { working = false }
        issue = nil
        await loadCatalog()
    }

    private func save(_ action: MCPPermission, client: MCPAccess.Client?) async {
        defer { working = false }
        issue = nil
        message = nil
        do {
            try await model.changePermission(action, for: client)
            if case .allow = action { message = "只读授权已生效。" }
            else { message = "已撤回授权，原始资料保持不变。" }
        } catch { issue = error.localizedDescription }
        await loadCatalog()
    }

    private func loadCatalog() async {
        do {
            let value = try await Task.detached(priority: .userInitiated) {
                try MCPAccess.registry().catalog()
            }.value
            catalog = value
            if selectedID == nil { selectedID = clients.first?.id }
            if current == nil { selectedID = nil }
            if !clients.contains(where: { $0.id == rotateID }) { rotateID = nil }
            if !clients.contains(where: { $0.id == filterID }) { filterID = nil }
            broken = false
        } catch {
            broken = true
            catalog = nil
            issue = error.localizedDescription
        }
        if page == .activity {
            events = []
            do { events = try await Task.detached { try MCPAudit.recent() }.value }
            catch { issue = error.localizedDescription }
        }
    }

    private func manage(_ action: MCPClientDecision) {
        guard !busy else { return }
        working = true
        message = nil
        issue = nil
        Task {
            defer { working = false }
            do {
                switch action {
                case .issue(let name, let format, let old):
                    let config = try connection.get()
                    let result = try await Task.detached {
                        try MCPAccess.registry().issue(name: name, replacing: old)
                    }.value
                    selectedID = result.client.id
                    rotateID = nil
                    newName = ""
                    try MCPPrivateClipboard.shared.copy(config.privateConfiguration(format, token: result.token))
                    message = Layout.copied
                    page = .access
                case .remove(let client):
                    try await Task.detached { try MCPAccess.registry().remove(client) }.value
                    selectedID = nil
                case .discard:
                    try await Task.detached { try MCPAccess.registry().discardPending() }.value
                case .transfer(let client, let shelf, let old):
                    let action = MCPPermission.allow(shelf, folderIDs: old.folderIDs, imagePreviews: old.imagePreviews)
                    try await model.changePermission(action, for: client, migrating: old)
                    message = "只读授权已转入所选客户端。"
                }
                NotificationCenter.default.post(name: MCPPermission.didChange, object: nil)
            } catch { issue = error.localizedDescription }
            await loadCatalog()
        }
    }

    private func apply(_ action: MCPPermission) {
        guard !busy else { return }
        let client = current
        working = true
        editor = nil
        Task { await save(action, client: client) }
    }

    private func check(_ connection: MCPConnection) {
        guard !busy else { return }
        checking = true
        service = nil
        if !broken { issue = nil }
        Task {
            defer { checking = false }
            do {
                let count = try await Task.detached(priority: .userInitiated) {
                    guard MCPProbe.isExecutable(connection.helper) else {
                        Desktop.log.warning("MCP standard helper missing or unavailable")
                        throw Problem(Layout.unavailableInstall)
                    }
                    return try MCPProbe.verify(helper: connection.helper)
                }.value
                service = "标准路径可用 · \(count) 个只读工具"
                message = "已核对两种 MCP 握手和工具清单。客户端注册状态需在对应客户端查看。"
            } catch {
                service = "检测失败"
                issue = (error as? Problem)?.message ?? Layout.unavailable
            }
        }
    }
}
