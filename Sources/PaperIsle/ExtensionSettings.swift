import SwiftUI

struct ExtensionSettings: View {
    private enum UI {
        static let iconSide: CGFloat = 42, iconSize: CGFloat = 21, inset: CGFloat = 16
        static let subtitle = "在计划中心同步项目、标签与任务，支持多级子任务。"
        static let writing = "润色选区、总结和复盘。日报、周报可一键整理素材并打开系统写作工具。"
        static let writingNotice = "只控制纸屿新增的入口。选择千问等扩展时，内容可能交给第三方处理。"
        static let enabled = "已启用", disabled = "未启用", enable = "启用 "
        static let version = "需要 Mac 版 OmniFocus 4 Pro"
        static let read = "读取范围", create = "写入任务", cache = "本机副本"
        static let readHint = "同步文件夹、项目、任务、标签、项目回顾和自定义透视目录。仅主动查看或追加回链时读取单项备注，不读取附件。"
        static let writeHint = "勾选直接同步。父任务影响下级，重复任务只完成本次。新建、编辑和设置重复均需确认。本机计划不会自动上传。"
        static let cacheHint = "关闭扩展会停止读写。已保存的任务和复盘仍在本机显示并参与统计。"
        static let mode = PreferencesLabel.refresh
        static let manual = "在同步详情或计划中心手动读取。直接开启后台同步，默认\(OmniRefresh.manual.backgroundCadence.title)读取一次。"
        static let timed = "仅在计划中心处于前台时定时读取。"
        static let background = PreferencesLabel.sync
        static let running = "后台只读取 OmniFocus。关闭主窗口后继续同步，退出纸屿后停止。"
        static let backgroundConfirm = "允许在后台读取 OmniFocus？"
        static let backgroundAllow = "开启后台自动同步"
        static let confirm = "允许自动读取 OmniFocus？"
        static let details = "读取全部项目、标签、任务、项目回顾和自定义透视目录，在本机保存明文副本。不会自动上传本机计划。可能启动 OmniFocus，首次使用需要系统自动化授权。" + PlannerLayout.upgrade
        static let allow = "允许自动读取"
        static let privacy = "OmniFocus 使用说明"
    }

    private struct Consent {
        let cadence: OmniRefresh
        let background: Bool
        var details: String {
            let scope = background ? UI.running : UI.timed
            return "\(UI.mode) · \(cadence.title)\n\(scope)\n\n\(UI.details)"
        }
    }

    @ObservedObject var model: Workspace
    let item: BuiltInExtension
    @UIState private var pending: Consent?
    @UIState private var problem: String?
    @UIState private var showSync = false
    @UIState private var showPerspectives = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: UI.inset) {
                Group {
                    VStack(alignment: .leading, spacing: UI.inset) {
                        heading(item)
                        switch item {
                        case .omniFocus:
                            if model.omniEnabled {
                                Divider()
                                refreshOptions
                                ActionSettings(model: model, waiting: true)
                                Button(OmniPerspectiveUI.action) { showPerspectives = true }
                                    .help(OmniPerspectiveUI.help)
                            }
                        case .appleIntelligence:
                            if model.appleWritingEnabled {
                                Divider()
                                AppleIntelligenceSettings()
                            }
                        }
                    }
                    .padding(UI.inset)
                    .background(Ink.sheet, in: RoundedRectangle(cornerRadius: PaperLayout.cornerRadius))
                    .overlay {
                        RoundedRectangle(cornerRadius: PaperLayout.cornerRadius)
                            .strokeBorder(Ink.edge, lineWidth: MistLayout.separator)
                    }
                }
                if item == .omniFocus {
                    if model.omniEnabled { CompanionShortcutsView() }
                    OmniPluginSettings(timer: model.preferencesWindow.timer, companion: model.preferencesWindow.companion)
                    VStack(alignment: .leading, spacing: MistLayout.interval) {
                        Text(UI.privacy).font(.headline)
                        detail(UI.read, UI.readHint)
                        detail(UI.create, UI.writeHint)
                        detail(UI.cache, UI.cacheHint)
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert(pending?.background == true ? UI.backgroundConfirm : UI.confirm,
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { value in
            Button(PlannerLayout.cancel, role: .cancel) {}
            Button(value.background ? UI.backgroundAllow : UI.allow) {
                save {
                    try $0.setRefresh(value.cadence)
                    try $0.setBackground(value.background)
                }
            }
        } message: { value in Text(value.details) }
        .onChange(of: model.omniEnabled) { _, enabled in if !enabled { showSync = false; showPerspectives = false } }
        .sheet(isPresented: $showPerspectives) { OmniPerspectiveSheet(model: model).paperTint() }
        .sheet(isPresented: $showSync) { OmniSyncDetailView(model: model).paperTint() }
    }

    private func heading(_ item: BuiltInExtension) -> some View {
        let enabled = model.extensions.enabled.contains(item)
        return HStack(spacing: PlannerLayout.gap) {
            Image(systemName: item.symbol).font(.system(size: UI.iconSize, weight: .medium))
                .foregroundStyle(enabled ? Ink.accent : Ink.secondary)
                .frame(width: UI.iconSide, height: UI.iconSide)
                .background(enabled ? Ink.selected : Ink.wash, in: RoundedRectangle(cornerRadius: PaperLayout.cornerRadius))
            VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                HStack {
                    Text(item.title).font(.title3.weight(.semibold))
                    Text(enabled ? UI.enabled : UI.disabled).font(.callout)
                        .foregroundStyle(enabled ? Ink.accent : Ink.secondary)
                }
                switch item {
                case .omniFocus:
                    Text(UI.subtitle).fixedSize(horizontal: false, vertical: true)
                    Text(UI.version).font(.callout).foregroundStyle(Ink.secondary)
                case .appleIntelligence:
                    Text(UI.writing).fixedSize(horizontal: false, vertical: true)
                    Text(UI.writingNotice).font(.callout).foregroundStyle(Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Toggle(UI.enable + item.title, isOn: Binding(get: { model.extensions.enabled.contains(item) },
                set: { value in save { $0.set(item, enabled: value) } }))
                .toggleStyle(.switch).labelsHidden().fixedSize().accessibilityLabel(UI.enable + item.title)
        }
    }

    private var refreshOptions: some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(UI.mode).fontWeight(.medium)
                Spacer()
                Button(OmniSyncUI.shortTitle) { showSync = true }
                    .controlSize(.small).help(OmniSyncUI.entryHint)
                Picker(UI.mode, selection: Binding(get: { model.extensions.refresh }, set: { value in
                    guard value != model.extensions.refresh else { return }
                    if value == .manual { save { try $0.setRefresh(value) } }
                    else { pending = Consent(cadence: value, background: model.extensions.background) }
                })) {
                    ForEach(OmniRefresh.allCases, id: \.self) { option in Text(option.title).tag(option) }
                }.labelsHidden().fixedSize()
            }
            HStack {
                Text(UI.background).fontWeight(.medium)
                Spacer()
                Toggle(UI.background, isOn: Binding(get: { model.extensions.background }, set: { active in
                    if active {
                        pending = Consent(cadence: model.extensions.refresh.backgroundCadence, background: true)
                    } else {
                        save { try $0.setBackground(false) }
                    }
                })).toggleStyle(.switch).labelsHidden().accessibilityLabel(UI.background)
            }
            if model.extensions.background {
                Text(UI.running).font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
                OmniRefreshStatusView(model: model)
            } else {
                Text(model.extensions.refresh == .manual ? UI.manual : UI.timed)
                    .font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func detail(_ label: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: PlannerLayout.gap) {
            Text(label).fixedSize()
            Text(text).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
        }.font(.callout)
    }

    private func save(_ change: (inout ExtensionPreferences) throws -> Void) {
        problem = nil
        do { try model.configureExtensions(change) } catch { problem = error.localizedDescription }
    }
}
