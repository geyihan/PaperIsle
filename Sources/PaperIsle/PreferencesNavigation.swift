import AppKit
import SwiftUI
import IsleCore

enum PreferencesLayout {
    static let minimum = CGSize(width: 760, height: 500)
    static let ideal = CGSize(width: 880, height: 640)
    static let compactWidth: CGFloat = 818
    static let compactSidebar: CGFloat = 188
    static let sidebar: CGFloat = 220
    static let inset: CGFloat = 20
    static let gap: CGFloat = 12
    static let row: CGFloat = 24
    static let singleLine = 1
    static let searchLimit = 100
    static let key = "PaperIsle.preferences.page"
    static let search = "搜索设置"
    static let noMatches = "没有匹配的设置"

    static func sidebarWidth(for width: CGFloat) -> CGFloat {
        guard width.isFinite, width > .zero, width >= compactWidth else { return compactSidebar }
        return sidebar
    }

    enum Sidebar {
        static let rowHeight: CGFloat = 40, compactRowHeight: CGFloat = 34, rowSpacing: CGFloat = 2, radius: CGFloat = 10
        static let labelSize: CGFloat = 14, symbolSize: CGFloat = 15, symbolWidth: CGFloat = 18
        static let searchHeight: CGFloat = 32, searchSize: CGFloat = 13, searchGap: CGFloat = 8
        static let appIcon: CGFloat = 32, appName: CGFloat = 13, subtitleSize: CGFloat = 12
        static let selected = 0.09, hover = 0.05, searchFill = 0.045
        static let searchSymbol = "magnifyingglass", clearSymbol = "xmark.circle.fill"
        static let clear = "清空搜索"
        static let versionKey = "CFBundleShortVersionString"
        static let versionLimit = 32
        static let versionSeparator: Character = "."

        static func height(in available: CGFloat) -> CGFloat {
            let count = CGFloat(PreferencesPage.allCases.count)
            guard available.isFinite, available > .zero, count > .zero else { return compactRowHeight }
            let height = (available + rowSpacing) / count - rowSpacing
            let minimum = min(compactRowHeight, height)
            return min(rowHeight, max(minimum, height.rounded(.down)))
        }

        static func subtitle(_ value: Any?) -> String {
            guard let version = value as? String, !version.isEmpty, version.utf8.count <= versionLimit,
                  version.split(separator: versionSeparator, omittingEmptySubsequences: false).allSatisfy({
                      !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber }
                  }) else { return PreferencesPage.title }
            return version
        }
    }
}

enum PreferencesLabel {
    static let startup = "启动"
    static let colors = "界面与配色"
    static let example = "示例内容", access = "访问范围"
    static let layout = "阅读布局", restoreLibrary = "恢复知识库"
    static let plugins = "可选插件", tools = "跟进与快捷操作", capabilities = "设备支持"
    static let privacy = "OmniFocus 使用说明"
    static let document = "文档"
    static let size = "正文字号"
    static let focus = "打开文档时进入专注阅读"
    static let focusHint = "阅读时按 ⇧⌘F 切换布局，也会记住选择。"
    static let backup = "知识库备份"
    static let restore = "从备份恢复…"
    static let permissions = "客户端授权"
    static let mount = "挂载文件夹…"
    static let mounts = "已挂载的文件夹"
    static let offline = "未连接"
    static let verify = "校验"
    static let sync = "后台自动同步"
    static let refresh = "计划刷新"
    static let install = "安装到 OmniFocus…"
}

enum PreferencesGroup: String, CaseIterable {
    case app = "纸屿"
    case workspace = "工作区"
    case extensions = "扩展"
    case privacy = "隐私与权限"
}

enum PreferencesPage: String, CaseIterable, Identifiable {
    case general, appearance, reading, libraries, planner, backup, omniFocus, appleCalendar, appleIntelligence, mcp, diagnostics
    static let title = "设置"
    static let local = "扩展开关只对这台 Mac 生效，不随知识库共享。"
    static let open = "打开计划中心"

    var id: String { rawValue }
    var info: (group: PreferencesGroup, title: String, icon: String, aliases: String) {
        switch self {
        case .general: (.app, "通用", "gearshape", "启动 恢复 笔记 标签")
        case .appearance: (.app, "外观", "circle.lefthalf.filled", "跟随系统 浅色 深色 界面 风格 简白 雾青 玻璃 透明")
        case .reading: (.app, "阅读与编辑", "book", "正文 字号 文档主题 专注 目录")
        case .libraries: (.workspace, "知识库", "books.vertical", "文件夹 挂载 只读 校验 示例 编辑 移除")
        case .planner: (.workspace, "计划中心", "calendar", "任务 每日容量与工作时段 默认时段 按星期调整 日历 标签显示 四象限 项目显示 负荷 今日聚焦 项目检查 停滞 积压 改期")
        case .backup: (.workspace, "备份与恢复", "clock.arrow.circlepath", "恢复 还原 知识库")
        case .mcp: (.privacy, "MCP 访问", "lock.shield", "授权 客户端 助手 权限")
        case .diagnostics: (.privacy, "诊断与快照", "stethoscope", "诊断 安全快照 导出 导入 设置状态")
        case .omniFocus: (.extensions, BuiltInExtension.omniFocus.title, BuiltInExtension.omniFocus.symbol,
                          "后台 同步 计划 刷新 工时 计时 客户工时 插件 安装 纸屿伴侣 在纸屿中查看 快捷指令")
        case .appleCalendar: (.extensions, AppleCalendarUI.title, AppleCalendarUI.icon,
                              "苹果日历 系统日历 时间网格 时间轴 忙碌时段 会议 读取 同步 颜色 权限")
        case .appleIntelligence: (.extensions, BuiltInExtension.appleIntelligence.title,
                                  BuiltInExtension.appleIntelligence.symbol, "写作 系统 润色 复盘")
        }
    }

    // Index only static labels. A field's complete title should work even if
    // the separate aliases are shorter or have different word boundaries.
    var labels: [String] {
        typealias Label = PreferencesLabel
        return switch self {
        case .general: [Label.startup, EditorRestorePolicy.label]
        case .appearance: [Label.colors, PaperStyle.label, MistLayout.glass]
        case .reading: [Label.document, Label.size, DocumentTheme.label, Label.layout, Label.focus, PaperStyle.outline]
        case .libraries: [Label.example, Desktop.showSample, Label.mounts, Label.mount, Label.verify]
        case .planner:
            [PlanProjectDisplay.label, PlannerSettingsRoute.title, PlannerSettingsRoute.actions, PlannerHomeLink.settingsTitle]
                + PlannerHomeLink.allCases.map(\.title) + PlannerSettingsRoute.allCases.map(\.rawValue)
        case .backup: [Label.backup, Label.restoreLibrary, Label.restore]
        case .mcp: [Label.access, Label.permissions]
        case .omniFocus: [Label.sync, Label.refresh, Label.tools, Label.plugins, Label.install, Label.privacy, "等待回复设置", "项目回顾"]
        case .appleCalendar: [AppleCalendarUI.grid, AppleCalendarUI.toggle, AppleCalendarUI.choose, AppleCalendarUI.enable]
        case .appleIntelligence: [Label.capabilities, "系统写作工具", "设备端模型", "重新检测"]
        case .diagnostics: ["设置诊断", "安全快照", "导出设置", "导入设置", "恢复设置"]
        }
    }

    static func matching(_ query: String) -> [Self] {
        let words = query.prefix(PreferencesLayout.searchLimit).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return allCases }
        return allCases.filter { page in
            let info = page.info
            let text = ([info.group.rawValue, info.title, info.aliases] + page.labels).joined(separator: " ")
            return words.allSatisfy { text.localizedStandardContains(String($0)) }
        }
    }
}

@MainActor
final class PreferencesNavigation: ObservableObject {
    @Published private(set) var page: PreferencesPage
    @Published private(set) var query = ""
    // An external shortcut can request the same page again after the user
    // has scrolled it out of view. Keep that request separate from defaults.
    @Published fileprivate(set) var presentationID = UUID()
    private let defaults: UserDefaults?

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        page = defaults?.string(forKey: PreferencesLayout.key).flatMap(PreferencesPage.init) ?? .general
    }

    var matches: [PreferencesPage] { PreferencesPage.matching(query) }

    func search(_ value: String) {
        query = String(value.prefix(PreferencesLayout.searchLimit))
    }

    func open(_ destination: PreferencesPage?) {
        presentationID = UUID()
        search("")
        guard let destination else { return }
        page = destination
        defaults?.set(destination.rawValue, forKey: PreferencesLayout.key)
    }

    func submit() {
        if let first = matches.first { open(first) }
    }

    func cancel(close: () -> Void) {
        if query.isEmpty { close() }
        else { search("") }
    }
}

struct PreferencesSidebar: View {
    private typealias UI = PreferencesLayout
    private typealias Style = PreferencesLayout.Sidebar
    private struct Reveal: Equatable {
        let presentationID: UUID
        let query: String
        let target: PreferencesPage?
        let height: CGFloat
    }

    @ObservedObject var navigation: PreferencesNavigation
    let close: () -> Void
    @FocusState private var searching: Bool
    @FocusState private var focusedPage: PreferencesPage?
    @UIState private var hovered: PreferencesPage?

    var body: some View {
        let matches = navigation.matches
        VStack(alignment: .leading, spacing: UI.gap) {
            searchBar
            GeometryReader { space in
                let height = Style.height(in: space.size.height)
                let reveal = Reveal(presentationID: navigation.presentationID, query: navigation.query,
                                    target: navigation.query.isEmpty ? navigation.page : matches.first,
                                    height: space.size.height)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: Style.rowSpacing) {
                            if matches.isEmpty {
                                Text(UI.noMatches).foregroundStyle(Ink.secondary).padding(UI.gap)
                            }
                            ForEach(matches) { page in
                                row(page, height: height).id(page.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .task(id: reveal) {
                        guard let target = reveal.target else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(target.id)
                    }
                }
            }
            application
        }
        .padding(.horizontal, UI.gap)
        .padding(.vertical, UI.inset)
    }

    private var searchBar: some View {
        HStack(spacing: Style.searchGap) {
            Image(systemName: Style.searchSymbol).foregroundStyle(Ink.secondary).accessibilityHidden(true)
            TextField(UI.search, text: Binding(get: { navigation.query }, set: { navigation.search($0) }))
                .textFieldStyle(.plain)
                .focused($searching)
                .onSubmit {
                    guard !navigation.matches.isEmpty else { return }
                    navigation.submit()
                    searching = false
                }
                .onExitCommand {
                    navigation.cancel(close: close)
                    searching = false
                }
            if !navigation.query.isEmpty {
                Button {
                    navigation.search("")
                    searching = true
                } label: {
                    Image(systemName: Style.clearSymbol)
                        .foregroundStyle(Ink.secondary)
                        .frame(width: Style.symbolWidth, height: UI.row)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(Style.clear).help(Style.clear)
            }
        }
        .font(.system(size: Style.searchSize))
        .foregroundStyle(Ink.primary)
        .padding(.horizontal, MistLayout.interval)
        .frame(height: Style.searchHeight)
        .background(Ink.primary.opacity(Style.searchFill), in: RoundedRectangle(cornerRadius: Style.radius))
        .overlay {
            if searching {
                RoundedRectangle(cornerRadius: Style.radius)
                    .strokeBorder(Ink.accent, lineWidth: MistLayout.separator).allowsHitTesting(false)
            }
        }
    }

    private func row(_ page: PreferencesPage, height: CGFloat) -> some View {
        let selected = page == navigation.page
        let opacity = selected ? Style.selected : (hovered == page ? Style.hover : .zero)
        return Button {
            searching = false
            navigation.open(page)
        } label: {
            HStack(spacing: UI.gap) {
                Image(systemName: page.info.icon)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: Style.symbolSize))
                    .frame(width: Style.symbolWidth)
                    .accessibilityHidden(true)
                Text(page.info.title).font(.system(size: Style.labelSize)).lineLimit(UI.singleLine)
            }
            .foregroundStyle(Ink.primary)
            .padding(.horizontal, UI.gap)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height)
            .background(Ink.primary.opacity(opacity), in: RoundedRectangle(cornerRadius: Style.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedPage, equals: page)
        .onMoveCommand { direction in move(from: page, direction: direction) }
        .onHover { inside in
            if inside { hovered = page }
            else if hovered == page { hovered = nil }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func move(from page: PreferencesPage, direction: MoveCommandDirection) {
        let pages = navigation.matches
        guard let index = pages.firstIndex(of: page) else { return }
        let next: Int
        switch direction {
        case .up where index > pages.startIndex: next = pages.index(before: index)
        case .down: next = pages.index(after: index)
        default: return
        }
        guard pages.indices.contains(next) else { return }
        navigation.open(pages[next])
        focusedPage = pages[next]
    }

    private var application: some View {
        let icon: NSImage? = NSApplication.shared.applicationIconImage
        let subtitle = Style.subtitle(Bundle.main.object(forInfoDictionaryKey: Style.versionKey))
        return HStack(spacing: MistLayout.interval) {
            if let icon {
                Image(nsImage: icon).resizable().scaledToFit()
                    .frame(width: Style.appIcon, height: Style.appIcon).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: Style.rowSpacing) {
                Text(Policy.displayName).font(.system(size: Style.appName)).foregroundStyle(Ink.primary)
                Text(verbatim: subtitle).font(.system(size: Style.subtitleSize)).foregroundStyle(Ink.secondary)
            }
        }
        .lineLimit(UI.singleLine)
        .padding(.horizontal, MistLayout.interval)
        .accessibilityElement(children: .combine)
    }
}
