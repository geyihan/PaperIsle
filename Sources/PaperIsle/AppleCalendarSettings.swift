import SwiftUI
import IsleCore

enum AppleCalendarUI {
    static let title = "Apple 日历"
    static let icon = "calendar.badge.clock"
    static let toggle = "读取 Apple 日历"
    static let choose = "选择日历…"
    static let enable = "启用并同步"
    static let save = "保存选择"
    static let refresh = "刷新列表"
    static let color = "颜色"
    static let busy = "计入忙碌"
    static let search = "搜索账户或日历"
    static let clear = "清空搜索", clearIcon = "xmark.circle.fill"
    static let noResults = "没有匹配的日历"
    static let other = "其他日历"
    static let all = "全选", none = "全不选", original = "恢复原色"
    static let allResults = "全选结果", clearResults = "取消选择结果", resetResults = "结果恢复原色"
    static let check = "checkmark.square.fill", mixed = "minus.square.fill", empty = "square"
    static let grid = "同步到计划中心"
    static let overview = "在日时间轴和周时间网格显示日程。重叠的忙碌时段只扣一次，全天日程只计数。空闲、已取消和已拒绝的日程不扣工时。"
    static let privacy = "点「读取本日会议」后才显示会议标题和地点。关闭扩展将停止读写，再次开启后需重新确认自动写入。"
    static let firstUse = "首次开启时，选择日历并保存后开始同步。"
    static let disabled = "已关闭，保留上次的日历选择、颜色和计时设置。"
    static let pending = "等待日历访问权限…"
    static let unsaved = "尚未启用，请选择日历并保存。"
    static let draft = "选择要同步的日历"
    static let hint = "取消「计入忙碌」后，日程仍显示，不占用可用工时。"
    static let shortcut = "Apple 日历…"
    static let link = "与「设置 → \(title)」共用开关，单独保存。"
    static let back = "返回每日容量"
    static let size = CGSize(width: 410, height: 436)
    static let listHeight: CGFloat = 226
    static let busyWidth: CGFloat = 56, colorWidth: CGFloat = 50
    static let row = PreferencesLayout.row + MistLayout.gap
    static func count(_ count: Int) -> String { "已选 \(count) 本日历" }
    static func summary(_ selected: Int, _ displayOnly: Int) -> String {
        "已选 \(selected) 本 · \(selected - displayOnly) 本计入忙碌"
    }
    static func fraction(_ selected: Int, _ count: Int) -> String { "\(selected)/\(count)" }
    static func caption(_ name: String, _ field: String) -> String { "\(name) · \(field)" }
}

/// Both entry points edit the same device preference. The capacity form never
/// owns a second copy of the calendar selection.
struct AppleCalendarSettings: View {
    private typealias UI = AppleCalendarUI
    private typealias Style = PreferencesSurface
    @EnvironmentObject private var workspace: Workspace
    @StateObject private var integration = CalendarIntegration()
    @UIState private var job: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: Style.sectionGap) {
            PreferencesBlock(UI.grid) {
                if integration.state.enabled || (!integration.editing && !integration.asking) {
                    PreferencesRow(UI.toggle) {
                        Toggle(UI.toggle, isOn: Binding(get: { integration.state.enabled }, set: { enabled in
                            if enabled { begin() }
                            else { job?.cancel(); integration.disable() }
                        }))
                        .toggleStyle(.switch).labelsHidden().fixedSize().accessibilityLabel(UI.toggle)
                    }
                }
                if integration.asking {
                    HStack {
                        ProgressView(UI.pending).controlSize(.small)
                        Spacer()
                        Button(PlannerLayout.cancel) { job?.cancel(); integration.cancel() }
                    }
                } else if integration.editing && !integration.state.enabled {
                    Text(UI.unsaved).foregroundStyle(Style.secondary)
                }
                VStack(alignment: .leading, spacing: Style.titleGap) {
                    Text(UI.overview)
                    Text(UI.privacy)
                }
                .font(.system(size: Style.detailFont)).foregroundStyle(Style.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if !integration.editing && !integration.asking { status }
            }
            if integration.editing {
                CalendarReadEditor(integration: integration, refresh: begin)
            } else {
                if let issue = integration.issue {
                    Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                if integration.state.enabled && integration.authorized && !integration.asking {
                    CalendarWriteSettings(model: workspace)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { integration.reload() }
        .onReceive(CalendarBusyFeed.changes) { _ in integration.reload() }
        .onDisappear { job?.cancel(); integration.cancel() }
    }

    @ViewBuilder private var status: some View {
        let saved = integration.state
        if saved.enabled {
            PreferencesRow(UI.summary(saved.selection.count, saved.displayOnly.count)) {
                Button(UI.choose, action: begin).buttonStyle(PreferencesActionStyle())
            }
            if integration.issue == nil && (!integration.authorized || saved.selection.isEmpty) {
                Text(integration.authorized ? CalendarIntegration.UI.required.message : CalendarIntegration.UI.denied.message)
                    .font(.callout).foregroundStyle(.orange)
            }
        } else {
            Text(saved.selection.isEmpty ? UI.firstUse : UI.disabled)
                .font(.system(size: Style.detailFont)).foregroundStyle(Style.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func begin() {
        job?.cancel()
        job = Task { await integration.begin() }
    }
}

private struct CalendarReadEditor: View {
    private typealias UI = AppleCalendarUI
    @ObservedObject var integration: CalendarIntegration
    let refresh: () -> Void
    @UIState private var search = ""

    var body: some View {
        let query = search.clean
        let groups = integration.accounts.compactMap { $0.matching(query) }
        let visible = groups.flatMap(\.ids)
        return PreferencesBlock(UI.draft) {
            HStack {
                Text(UI.summary(integration.selected.count, integration.displayOnly.count)).font(.callout)
                Spacer()
                Button(UI.refresh, action: refresh)
            }
            HStack {
                TextField(UI.search, text: Binding(get: { search }, set: {
                    search = String($0.prefix(PreferencesLayout.searchLimit))
                })).textFieldStyle(.roundedBorder)
                if !search.isEmpty { IconButton(UI.clearIcon, UI.clear) { search = "" } }
            }
            HStack {
                Button(query.isEmpty ? UI.all : UI.allResults) { integration.choose(visible, enabled: true) }
                    .disabled(visible.allSatisfy { integration.selected[$0] != nil })
                Group {
                    Button(query.isEmpty ? UI.none : UI.clearResults) { integration.choose(visible, enabled: false) }
                    Button(query.isEmpty ? UI.original : UI.resetResults) { integration.resetColors(visible) }
                }.disabled(!visible.contains { integration.selected[$0] != nil })
            }.controlSize(.small)
            if groups.isEmpty {
                Text(UI.noResults).foregroundStyle(Ink.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: .zero) {
                        ForEach(groups) { group in
                            accountHeader(group)
                            ForEach(group.rows) { row in calendar(row) }
                        }
                    }
                }
                .frame(height: min(UI.listHeight, CGFloat(groups.count + visible.count) * UI.row))
            }
            Text(UI.hint).font(.callout).foregroundStyle(Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let issue = integration.issue {
                Text(issue).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(PlannerLayout.cancel) { integration.cancel() }
                Button(integration.state.enabled ? UI.save : UI.enable) { integration.save() }
                    .mistPrimaryAction().disabled(integration.selected.isEmpty)
            }
        }.disabled(integration.asking)
    }

    private func accountHeader(_ group: CalendarReadAccount) -> some View {
        let ids = group.ids
        let count = ids.filter { integration.selected[$0] != nil }.count
        let all = count == ids.count
        let icon = all ? UI.check : (count == .zero ? UI.empty : UI.mixed)
        return HStack {
            Button {
                integration.choose(ids, enabled: !all)
            } label: {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: icon).foregroundStyle(count == .zero ? Ink.secondary : Color.accentColor)
                    Text(verbatim: group.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Text(UI.fraction(count, ids.count)).font(.caption).monospacedDigit().fixedSize()
                }
            }
            .buttonStyle(.plain).help(Text(verbatim: group.name))
            .accessibilityLabel(Text(verbatim: group.name))
            .accessibilityValue(Text(UI.fraction(count, ids.count)))
            .accessibilityHint(Text(all ? UI.none : UI.all))
            Spacer()
            Text(UI.busy).font(.caption).frame(width: UI.busyWidth)
            Text(UI.color).font(.caption).frame(width: UI.colorWidth)
        }
        .frame(height: UI.row)
    }

    private func calendar(_ row: CalendarReadAccount.Row) -> some View {
        let id = row.id
        return HStack {
            Toggle(isOn: Binding(get: { integration.selected[id] != nil },
                                 set: { integration.choose(id, enabled: $0) })) {
                Text(verbatim: row.name).lineLimit(1).truncationMode(.middle)
                    .help(Text(verbatim: row.source.label))
            }.toggleStyle(.checkbox)
            Spacer()
            Toggle(UI.busy, isOn: Binding(get: {
                integration.selected[id] != nil && !integration.displayOnly.contains(id)
            }, set: { integration.setBusy(id, enabled: $0) }))
                .toggleStyle(.checkbox).labelsHidden().frame(width: UI.busyWidth)
                .accessibilityLabel(Text(verbatim: UI.caption(row.name, UI.busy)))
                .disabled(integration.selected[id] == nil)
            ColorPicker(UI.color, selection: Binding(get: {
                integration.selected[id].flatMap(PlaceRGB.init)?.color ?? row.source.color?.color ?? Ink.accent
            }, set: { color in
                if let value = PlaceRGB(color: color) { integration.color(id, hex: value.hex) }
            }), supportsOpacity: false)
            .labelsHidden().frame(width: UI.colorWidth)
            .accessibilityLabel(Text(verbatim: UI.caption(row.name, UI.color)))
            .disabled(integration.selected[id] == nil)
        }
        .frame(height: UI.row)
    }
}
