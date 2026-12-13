import SwiftUI
import IsleCore
import OSLog

/// Each client gets a single, consistent preview and clipboard value.
struct MCPClientSetup: View {
    private enum Layout {
        static let rail: CGFloat = 210, padding: CGFloat = 14, gap: CGFloat = 10
        static let tiny: CGFloat = 4, codeSize: CGFloat = 12, radius: CGFloat = 6
        static let lines = 2
        static let rowHeight: CGFloat = 27, headingHeight: CGFloat = 24
        static let search = "查找客户端"
        static let install = "将「\(MCPConnection.applicationName)」放入系统「应用程序」文件夹，保留原名。"
        static let pathLabel = "程序路径"
        static let copyPath = "复制程序路径"
        static let failed = "无法生成标准 MCP 配置。"
        static let clipboard = "无法写入剪贴板。"
        static let note = "合并配置时保留其他服务。复制不会修改客户端设置。"
        static let manualNote = "程序路径按原样填写，不加引号。参数和环境变量留空。"
    }

    let connection: MCPConnection
    @Binding var selection: MCPClientSelection
    let feedback: (String?, String?) -> Void
    @UIState private var search = ""

    @UIState private var hovered: MCPClient?

    private var clients: [MCPClient] { MCPClient.matching(search) }

    private func select(_ client: MCPClient) {
        guard client != selection.client else { return }
        selection = MCPClientSelection(client)
        feedback(nil, nil)
    }

    private func row(_ client: MCPClient) -> some View {
        let current = selection.client == client
        return Button { select(client) } label: {
            Text(client.rawValue)
                .fontWeight(current ? .medium : .regular)
                .foregroundStyle(current ? Ink.accent : Ink.primary).lineLimit(1)
                .padding(.horizontal, Layout.gap)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: Layout.rowHeight)
                .background(current ? Ink.selected : (hovered == client ? Ink.wash : .clear),
                            in: RoundedRectangle(cornerRadius: Layout.radius))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(current ? .isSelected : [])
        .onHover { inside in
            if inside { hovered = client }
            else if hovered == client { hovered = nil }
        }
        .id(client)
    }

    private var navigation: some View {
        let matches = clients
        return ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: .zero) {
                    ForEach(MCPClient.Section.allCases, id: \.self) { group in
                        let available = matches.filter { $0.profile.section == group }
                        if !available.isEmpty {
                            Text(group.rawValue).font(.caption.weight(.medium)).foregroundStyle(Ink.secondary)
                                .padding(.leading, Layout.gap).frame(height: Layout.headingHeight)
                                .padding(.top, Layout.tiny)
                            ForEach(available, id: \.self) { client in row(client) }
                        }
                    }
                }.padding(.horizontal, Layout.gap).padding(.bottom, Layout.gap)
            }
            .onAppear { if selection.client != .generic { scroll.scrollTo(selection.client) } }
            .onChange(of: matches) { _, items in
                guard let first = items.first else { return }
                if !items.contains(selection.client) { select(first) }
                scroll.scrollTo(selection.client)
            }
        }
    }

    private var recipe: Binding<MCPRecipe> {
        Binding(get: { selection.recipe }, set: {
            selection = MCPClientSelection(selection.client, preferred: $0)
            feedback(nil, nil)
        })
    }

    var body: some View {
        HStack(spacing: .zero) {
            VStack(spacing: Layout.tiny) {
                HStack(spacing: Layout.tiny) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(Layout.search, text: $search).textFieldStyle(.plain)
                        .onChange(of: search) { _, value in
                            let limited = String(value.prefix(Policy.maxQuery))
                            if limited != value { search = limited }
                        }
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空查找")
                    }
                }.padding(Layout.gap)
                Divider()
                navigation
            }
            .frame(width: Layout.rail)
            .background(Ink.sidebar)
            Divider()
            if clients.isEmpty {
                VStack(spacing: Layout.gap) {
                    Text("没有匹配的客户端").foregroundStyle(.secondary)
                    Button("使用通用 MCP 配置") {
                        search = ""
                        select(.generic)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                details
            }
        }
        .background(Ink.sheet)
        .clipShape(RoundedRectangle(cornerRadius: Layout.radius))
        .overlay(RoundedRectangle(cornerRadius: Layout.radius).stroke(Ink.edge))
    }

    private var note: String {
        switch selection.recipe {
        case .command(let cli): return "在使用客户端的 Mac 上执行，终端需能找到 \(cli.rawValue) 命令。"
        case .manual: return Layout.manualNote
        default: return Layout.note
        }
    }

    private var details: some View {
        let client = selection.client
        let formats = client.profile.formats
        return VStack(alignment: .leading, spacing: Layout.gap) {
            HStack {
                Text(client.rawValue).font(.headline).lineLimit(1)
                Spacer()
                if formats.count > 1 {
                    Picker("接入方式", selection: recipe) {
                        ForEach(formats, id: \.self) { format in
                            Text(format.label).tag(format)
                        }
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                } else {
                    Text(selection.recipe.label).font(.callout).foregroundStyle(.secondary)
                }
            }
            Text(selection.recipe.guidance(for: client))
                .font(.callout).lineLimit(Layout.lines).textSelection(.enabled)
            Label(Layout.install, systemImage: "folder")
                .font(.callout).foregroundStyle(Ink.secondary).lineLimit(Layout.lines)
            if let value = try? connection.configuration(selection.recipe) {
                ScrollView {
                    Text(verbatim: value)
                        .font(.system(size: Layout.codeSize, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(Layout.gap)
                }
                .id(selection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Ink.chrome, in: RoundedRectangle(cornerRadius: Layout.radius))
                Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(Layout.lines)
                HStack {
                    Button(Layout.copyPath) {
                        copy(connection.helper.path, label: Layout.pathLabel)
                    }
                    Spacer()
                    Button(selection.recipe.button) {
                        copy(value, label: selection.recipe.label)
                    }.themedPrimary()
                }
            } else {
                Text(Layout.failed).foregroundStyle(.red)
                Spacer()
            }
        }.padding(Layout.padding).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func copy(_ text: String, label: String) {
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(text, forType: .string) else {
            Desktop.log.error("MCP clipboard write failed")
            feedback(nil, Layout.clipboard)
            return
        }
        Desktop.log.info("MCP standard configuration copied format=\(label, privacy: .public)")
        feedback("已复制 \(selection.client.rawValue) 的\(label)。", nil)
    }
}
