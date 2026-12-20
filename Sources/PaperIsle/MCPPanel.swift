import SwiftUI
import OSLog
import IsleCore

@MainActor
struct MCPPanel: View {
    static let menu = "MCP 访问…"

    enum Page: CaseIterable {
        case connect, access
    }

    private enum Layout {
        static let width: CGFloat = 776, height: CGFloat = 536
        static let inset: CGFloat = 20, gap: CGFloat = 12, small: CGFloat = 5
        static let rowPadding: CGFloat = 8, radius: CGFloat = 6
        static let detailLines = 2
        static let folder = "folder", granted = "checkmark.circle.fill", missing = "externaldrive.badge.exclamationmark"
        static let header = "MCP 访问"
        static let disclosure = "配置不含个人路径或授权。每位用户需在自己的 Mac 上授权，客户端可能将读取结果发给模型。"
        static let accessDisclosure = "同一用户和数据目录下的客户端共用只读范围。客户端可能将读取结果发给模型。"
        static let unavailableInstall = "标准位置未找到可用服务。请将完整的「\(MCPConnection.applicationName)」放入系统「应用程序」文件夹后重新检测。"
        static let detect = "检测标准路径"
        static let noGrants = "尚未授权知识库。连接后只能查看工具列表。"
        static let grantedNote = "授权在本机共享。撤回后下次调用生效。"
        static let configure = "设置范围…", edit = "修改范围…", revoke = "撤回授权…"
        static let invalid = "文件夹已失效 · 暂停读取", inactive = "未授权"
        static let allowAll = "允许整库只读访问", allowFolders = "允许读取所选文件夹"
        static let allowNote = "范围包含子目录、今后新建或移入的文档、标签、属性、附件名和可提取的原文。客户端已收到的内容无法收回。"
        static let previewsOn = "允许读取文字和图片预览。客户端可能将图片发送给模型，不提供原图文件。"
        static let previewsOff = "只允许读取文字，图片预览关闭。"
        static let images = "文字和图片预览", textOnly = "仅文字"
        static let noPrivate = "不提供草稿、历史、私人摘录、OCR 缓存或附件文件本身。"
        static let failed = "暂时无法读取授权。可刷新重试，或撤回全部授权。"
        static let unavailable = "无法检测服务，已保留当前授权。"
    }

    @ObservedObject var model: Workspace
    @Environment(\.dismiss) private var dismiss
    @UIState private var grants: [MCPAccess.Grant]?
    @UIState private var pending: MCPPermission?
    @UIState private var editor: MCPRangeDraft?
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

    private var accessTitle: String {
        guard let grants else { return "知识库授权" }
        return "知识库授权 · \(grants.count)"
    }

    var body: some View {
        VStack(spacing: .zero) {
            if let editor {
                MCPRangeEditor(editor, cancel: { self.editor = nil }, confirm: { pending = $0 })
            } else {
                content
            }
        }
        .padding(Layout.inset)
        .frame(width: Layout.width, height: Layout.height)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task { await reload() }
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
                Text((previews ? Layout.previewsOn : Layout.previewsOff) + Layout.allowNote)
            } else {
                Text("文档和原件保持不变。客户端已经收到的内容无法收回。")
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Layout.gap) {
            HStack(spacing: Layout.gap) {
                Text(Layout.header).font(.title2.weight(.semibold))
                Picker("管理", selection: $page) {
                    Text("连接客户端").tag(Page.connect)
                    Text(accessTitle).tag(Page.access)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    .onChange(of: page) { _, _ in message = nil }
                Spacer()
                if page == .connect, let service { Text(service).font(.callout).foregroundStyle(.secondary) }
                if page == .access {
                    IconButton("arrow.clockwise", "刷新本机授权") { refresh() }
                } else if case .success(let config) = connection {
                    Button(Layout.detect) { check(config) }
                }
            }
            Text(page == .connect ? Layout.disclosure : Layout.accessDisclosure).foregroundStyle(.secondary).font(.callout)
            switch page {
            case .connect:
                switch connection {
                case .failure(let error):
                    Text(error.localizedDescription).frame(maxWidth: .infinity, maxHeight: .infinity)
                case .success(let config):
                    MCPClientSetup(connection: config, selection: $selection) { notice, failure in
                        message = notice
                        if !broken { issue = failure }
                    }
                }
            case .access:
                libraries
                HStack {
                    Text(Layout.noPrivate).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("撤回全部…", role: .destructive) { pending = .revokeAll }
                        .disabled(!broken && grants?.isEmpty != false)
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

    private var prompt: String {
        switch pending {
        case .allow(let shelf, let roots, _, _):
            if let roots { return "允许 MCP 客户端读取「\(shelf.displayName)」中选定的 \(roots.count) 个文件夹？" }
            return "允许 MCP 客户端读取整个「\(shelf.displayName)」？"
        case .revoke: return "撤回该库的 MCP 访问权限？"
        case .revokeAll: return "撤回此电脑上纸屿的全部 MCP 授权？"
        case nil: return Layout.header
        }
    }

    private var libraries: some View {
        let list = inventory
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: .zero) {
                if broken {
                    Text(Layout.failed).padding(Layout.gap)
                } else if grants == nil {
                    Text("正在读取本机授权…").padding(Layout.gap)
                } else if list.shelves.isEmpty && list.detached.isEmpty {
                    Text("没有可授权的知识库。挂载后可在这里授权。").padding(Layout.gap)
                } else {
                    ForEach(list.shelves) { shelf in
                        let grant = list.grant(for: shelf)
                        let invalid = grant != nil && !list.allowed(shelf)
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
                Image(systemName: missing ? Layout.missing : (granted ? Layout.granted : Layout.folder))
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

    private func reload(after action: MCPPermission? = nil) async {
        guard !working else { return }
        working = true
        defer { working = false }
        issue = nil
        if let action {
            message = nil
            do {
                try await model.changePermission(action)
                if case .allow = action { message = "只读授权已生效。" }
                else { message = "已撤回授权，原始资料保持不变。" }
            } catch { issue = error.localizedDescription }
        }
        do {
            grants = try await Task.detached(priority: .userInitiated) { try MCPAccess.grants() }.value
            broken = false
        } catch {
            broken = true
            grants = nil
            issue = error.localizedDescription
        }
    }

    private func apply(_ action: MCPPermission) {
        guard !busy else { return }
        editor = nil
        Task { await reload(after: action) }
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
