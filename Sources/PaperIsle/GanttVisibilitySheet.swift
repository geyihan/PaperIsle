import SwiftUI
import IsleCore
import OSLog

enum GanttVisibilityUI {
    static let title = "项目显示", heading = "甘特图项目显示", hideHere = "在甘特图中隐藏此项目"
    static let showIcon = "eye", hiddenIcon = "eye.slash", hide = "隐藏", completed = "隐藏已完成项目"
    static let completedHelp = "当前来源和分组内，项目的所有任务都已完成时隐藏，包括其他日期、父任务和临时工作。有未完成任务时自动恢复。"
    static let scope = "只影响本机甘特图。手动隐藏的项目跨时段生效，不会修改日历或 OmniFocus。"
    static let auto = "已完成，自动隐藏", bulk = "隐藏搜索结果", restore = "恢复全部"
    static let restoreHelp = "清除所有时段的手动隐藏记录，并关闭自动隐藏已完成项目"
    static let noMatch = "当前时段和筛选范围内没有匹配的项目。收件箱和无项目不参与隐藏。"
    static let reset = "重置甘特图显示设置", failed = "无法更改项目显示"
    static let stale = Problem("甘特图或显示设置已变化，请重新打开项目显示。")
    static let apply = "确定", width: CGFloat = 620, height: CGFloat = 460
    static let lines = 1
    static func hidden(_ count: Int) -> String { "已隐藏 \(count)" }
    static func tasks(_ count: Int) -> String { "本期 \(count) 项" }
    static func summary(_ manual: Int, _ current: Int) -> String { "手动隐藏 \(manual) 个项目 · 本期隐藏 \(current) 个" }
    static func empty(_ count: Int) -> String { "本期已隐藏 \(count) 个项目。可调整项目显示或清除筛选。" }
}

struct GanttVisibilityButton: View {
    private typealias UI = GanttVisibilityUI
    let listing: GanttListing?
    let open: () -> Void

    var body: some View {
        let count = listing?.hiddenIDs.count ?? .zero
        let title = count > .zero ? UI.hidden(count) : UI.title
        let active = listing.map { $0.visibility != GanttVisibility() } ?? false
        let icon = active ? UI.hiddenIcon : UI.showIcon
        Button(action: open) {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: icon).fixedSize()
                Image(systemName: icon)
            }
        }
        .accessibilityLabel(UI.title).accessibilityValue(UI.hidden(count))
        .help(UI.heading).disabled(listing == nil)
    }
}

struct GanttVisibilitySheet: View {
    private typealias UI = GanttVisibilityUI
    private typealias Project = GanttProjection.Project
    private let projects: [Project]
    private let current: Bool
    private let save: (GanttVisibility) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: GanttVisibility
    @UIState private var query = ""
    @UIState private var issue: String?

    init(projects: [GanttProjection.Project], initial: GanttVisibility, current: Bool,
         save: @escaping (GanttVisibility) throws -> Void) {
        self.projects = projects.filter { GanttVisibility.canHide($0.id) }
        self.current = current
        self.save = save
        _draft = UIState(initialValue: initial)
    }

    var body: some View {
        let valid = PlanChoiceLayout.valid(query)
        let term = valid ? query.clean : ""
        let matches = !valid ? [] : term.isEmpty ? projects :
            projects.filter { $0.title.localizedCaseInsensitiveContains(term) }
        let manual = draft.hidden.count
        let count = projects.lazy.filter { draft.hides($0) }.count
        VStack(alignment: .leading, spacing: .zero) {
            VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                HStack {
                    Text(UI.heading).font(.title3.weight(.semibold))
                    Spacer()
                    Toggle(UI.completed, isOn: $draft.hideCompleted).toggleStyle(.checkbox)
                        .help(UI.completedHelp)
                }
                Text(UI.scope).font(.callout).foregroundStyle(Ink.secondary)
                HStack(spacing: MistLayout.interval) {
                    PlanChoiceSearch(text: $query)
                    Button(UI.bulk) { hide(matches) }
                        .disabled(term.isEmpty || matches.isEmpty || !current)
                }
            }.padding(PlannerLayout.margin)
            Divider()
            PlanChoiceList(valid: valid, empty: matches.isEmpty, hint: UI.noMatch) {
                ForEach(matches) { project in row(project) }
            }
            Divider()
            HStack(spacing: MistLayout.interval) {
                Button(UI.restore) { draft = GanttVisibility(); issue = nil }
                    .disabled(draft == GanttVisibility() || !current)
                    .help(UI.restoreHelp)
                if let problem = current ? issue : UI.stale.message {
                    Text(verbatim: problem).foregroundStyle(.red).font(.callout)
                } else {
                    Text(UI.summary(manual, count)).font(.callout).foregroundStyle(Ink.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: .zero)
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(UI.apply) { apply() }.keyboardShortcut(.defaultAction).mistPrimaryAction()
                    .disabled(!current || !valid)
            }
            .padding(.horizontal, PlannerLayout.margin)
            .frame(height: PlanChoiceLayout.footerHeight)
        }
        .frame(width: UI.width, height: UI.height)
        .onChange(of: query) { _, _ in issue = nil }
        .mistSheet().foregroundStyle(Ink.primary)
    }

    private func row(_ project: Project) -> some View {
        let hidden = draft.hidden.contains(project.id)
        return HStack(spacing: MistLayout.interval) {
            Text(verbatim: project.title).lineLimit(UI.lines).truncationMode(.middle).help(project.title)
            Spacer()
            if project.allCompleted && draft.hideCompleted && !hidden {
                Text(UI.auto).font(.callout).foregroundStyle(Ink.secondary)
            }
            Text(UI.tasks(project.rows.count)).monospacedDigit().font(.callout).foregroundStyle(Ink.secondary)
            Toggle(UI.hide, isOn: Binding(get: { draft.hidden.contains(project.id) }, set: { value in
                if value { hide([project]) }
                else { draft.hidden.remove(project.id); issue = nil }
            })).toggleStyle(.checkbox).disabled(!current)
                .accessibilityLabel(UI.hide + project.title)
        }
        .padding(.horizontal, MistLayout.interval).frame(height: PlanChoiceLayout.rowHeight)
        .background(hidden ? Ink.selected : .clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func hide(_ matches: [Project]) {
        guard current, !matches.isEmpty else { return }
        let next = draft.hidden.union(matches.map(\.id))
        guard next.count <= PlanPolicy.maxPreferences else { issue = GanttVisibility.full.message; return }
        draft.hidden = next
        issue = nil
    }

    private func apply() {
        guard current, PlanChoiceLayout.valid(query) else { return }
        do {
            try save(draft)
            dismiss()
        } catch {
            issue = error.localizedDescription
            PlanArchivePolicy.log.warning("Rejected Gantt visibility change")
        }
    }
}
