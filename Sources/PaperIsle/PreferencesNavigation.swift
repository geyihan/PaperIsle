import SwiftUI

enum PreferencesLayout {
    static let minimum = CGSize(width: 760, height: 500)
    static let ideal = CGSize(width: 892, height: 590)
    static let compactWidth: CGFloat = 818
    static let compactSidebar: CGFloat = 168
    static let sidebar: CGFloat = 210
    static let inset: CGFloat = 20
    static let gap: CGFloat = 12
    static let row: CGFloat = 24
    static let searchLimit = 100
    static let key = "PaperIsle.preferences.page"
    static let search = "搜索设置"
    static let noMatches = "没有匹配的设置"
    static let done = "完成"
}

enum PreferencesLabel {
    static let startup = "启动"
    static let colors = "界面与配色"
    static let document = "文档"
    static let size = "正文字号"
    static let focus = "打开文档时进入专注阅读"
    static let focusHint = "阅读时按 ⇧⌘F 切换布局，也会记住选择。"
    static let backup = "知识库备份"
    static let backupHint = "选择备份，在恢复前核对内容和目标位置。"
    static let restore = "从备份恢复…"
    static let permissions = "客户端授权"
    static let accessHint = "管理各客户端可访问的知识库和资料范围，查看连接状态或撤销授权。"
    static let mount = "挂载文件夹…"
    static let mounts = "已挂载的文件夹"
    static let offline = "未连接"
    static let verify = "校验"
    static let separator = "chevron.right"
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
    case general, appearance, reading, libraries, planner, backup, omniFocus, appleCalendar, appleIntelligence, mcp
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
        case .reading: [Label.document, Label.size, DocumentTheme.label, Label.focus, PaperStyle.outline]
        case .libraries: [Desktop.showSample, Label.mounts, Label.mount, Label.verify]
        case .planner:
            [PlanProjectDisplay.label, PlannerSettingsRoute.title, PlannerHomeLink.settingsTitle]
                + PlannerHomeLink.allCases.map(\.title) + PlannerSettingsRoute.allCases.map(\.rawValue)
        case .backup: [Label.backup, Label.restore]
        case .mcp: [Label.permissions]
        case .omniFocus: [Label.sync, Label.refresh, Label.install, "等待回复设置", "项目回顾"]
        case .appleCalendar: [AppleCalendarUI.toggle, AppleCalendarUI.choose, AppleCalendarUI.enable]
        case .appleIntelligence: ["系统写作工具", "设备端模型", "重新检测"]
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
        search("")
        guard let destination else { return }
        page = destination
        defaults?.set(destination.rawValue, forKey: PreferencesLayout.key)
    }

    func submit() {
        if let first = matches.first { open(first) }
    }
}

struct PreferencesSidebar: View {
    private typealias UI = PreferencesLayout
    @ObservedObject var navigation: PreferencesNavigation
    @FocusState private var searching: Bool

    var body: some View {
        let matches = navigation.matches
        VStack(spacing: .zero) {
            TextField(UI.search, text: Binding(get: { navigation.query }, set: { navigation.search($0) }))
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .onSubmit { navigation.submit() }
                .onExitCommand { navigation.search(""); searching = false }
                .padding(UI.gap)
            if matches.isEmpty {
                Text(UI.noMatches).foregroundStyle(.secondary).padding()
                Spacer()
            } else {
                List(selection: Binding<PreferencesPage?>(get: { navigation.page }, set: {
                    if let target = $0 { navigation.open(target) }
                })) {
                    ForEach(PreferencesGroup.allCases, id: \.self) { group in
                        let pages = matches.filter { $0.info.group == group }
                        if !pages.isEmpty {
                            Section(group.rawValue) {
                                ForEach(pages) { page in
                                    Label(page.info.title, systemImage: page.info.icon)
                                        .frame(minHeight: UI.row).tag(page)
                                        .listRowSeparator(.hidden)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .background(.bar)
    }
}
