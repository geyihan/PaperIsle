import SwiftUI
import IsleCore

enum PlannerHomeUI {
    static let back = "返回知识库"
    static let views = "计划视图"
    static let hide = "收起主页侧栏", show = "展开主页侧栏"
    static let sidebar = "sidebar.left", pins = "pin"
    static let pending = "请先保存或取消当前编辑"
}

/// The title bar stays above the scrolling planner, including at the smallest
/// window size. All destinations remain available if their sidebar rows are hidden.
struct PlannerHomeBar: View {
    @ObservedObject var model: Workspace
    let sidebar: Bool
    let toggleSidebar: () -> Void
    @Environment(\.paperStyle) private var style
    @AppStorage(GoalsUI.entryVisibleKey) private var goalsEntryVisible = GoalsUI.entryDefault
    private typealias UI = PlannerHomeUI

    var body: some View {
        HStack(spacing: MistLayout.interval) {
            IconButton(UI.sidebar, sidebar ? UI.hide : UI.show, active: sidebar, action: toggleSidebar)
            Button { model.closePlannerHome() } label: {
                Label(UI.back, systemImage: PlannerLayout.backIcon).navigationTarget()
            }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                .disabled(model.plannerHomeLocked)
            Spacer(minLength: MistLayout.gap)
            ViewThatFits(in: .horizontal) {
                destinations.navigationSegments().fixedSize()
                destinations.pickerStyle(.menu).labelsHidden()
            }
            .disabled(model.plannerHomeLocked)
            .help(model.plannerHomeLocked ? UI.pending : UI.views)
            Menu {
                PlannerHomeOptions()
                Divider()
                GoalsEntryOptionToggle()
            } label: { Label(PlannerHomeLink.settingsTitle, systemImage: UI.pins) }
            .menuStyle(.borderlessButton).fixedSize()
        }
        .padding(.leading, model.visibleEditorTabs.isEmpty ? MistLayout.lightsClearance : MistLayout.toolbarInset)
        .padding(.trailing, MistLayout.toolbarInset)
        .frame(height: style == .plain ? PaperLayout.barHeight : Desktop.toolbarHeight)
        .background(style == .plain ? Ink.sheet : Ink.chrome)
    }

    private var destinations: some View {
        let current = model.plannerHomeSection ?? .calendar
        let target = current == .projects || current == .gantt || (current == .goals && !goalsEntryVisible)
            ? PlanCenter.Section.calendar : current
        return Picker(UI.views, selection: Binding(get: { target }, set: { section in
            model.openPlannerHome(section)
        })) {
            ForEach(PlannerHomeLink.allCases) { link in
                Text(link.icon.item.title).tag(link.section)
            }
            if goalsEntryVisible {
                Text(GoalsUI.title).tag(PlanCenter.Section.goals)
            }
            Text(OmniTodayUI.shortTitle).tag(PlanCenter.Section.today)
        }
    }
}

struct PlannerHomePane: View {
    @ObservedObject var model: Workspace

    var body: some View {
        GeometryReader { proxy in
            let width = max(PlannerLayout.min.width, proxy.size.width)
            let height = max(PlannerLayout.min.height, proxy.size.height)
            let axes: Axis.Set = (width > proxy.size.width ? Axis.Set.horizontal : [])
                .union(height > proxy.size.height ? .vertical : [])
            // Keep a single view identity across resizing and sidebar toggles.
            // Never disable scrolling in the environment: the timeline owns its own scroll views.
            ScrollView(axes) {
                PlanCenter(model: model, size: CGSize(width: width, height: height), embedded: true)
                    .environmentObject(model)
            }
        }
    }
}
