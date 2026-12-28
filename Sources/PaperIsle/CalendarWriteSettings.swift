import SwiftUI
import IsleCore
import OSLog

enum CalendarWriteUI {
    static let title = "将任务排期写入 Apple 日历"
    static let configure = "配置写入…", pause = "暂停写入", off = "写入已关闭"
    static let overview = "选择任务来源和目标日历。暂停写入或关闭日历时保留已有日程。"
    static let inbound = "关联日程改期时只更新纸屿本机排期，写回 OmniFocus 仍需单独确认。" + CalendarSyncPolicy.partsHint
    static let automatic = "自动同步", manual = "手动同步", mode = "同步方式"
    static let titles = "使用任务标题", privateTitle = "用「\(CalendarSyncPolicy.busyTitle)」代替任务标题写入日历。"
    static let disclose = "任务标题将写入目标日历，共享日历的其他人也可能看到。"
    static let autoHelp = "保存后自动写入今天起符合规则的未完成排期，并持续更新已有关联。"
    static let manualHelp = "保存后，可在「\(CalendarSyncPolicy.manage)」中选择要写入的任务。"
    static let allOrigins = "全部来源", chooseOrigin = "请选择至少一种任务来源。"
    static let omniDisabled = "启用 OmniFocus 扩展后，可选择该来源。"
    static let destination = "默认日历", skip = "未匹配时不写入", inherit = "跟随上级或默认"
    static let priority = "优先采用项目规则，再查找最近的 OmniFocus 上级文件夹，最后使用默认日历。"
    static let unavailable = "目标日历不可用", inactive = "无可写日历，请检查账号权限。"
    static let matching = "匹配全部同名项", matchingHelp = "匹配所选来源的全部项目和文件夹。跳过重名项，保留已有规则。"
    static let assigned = "只看已指定", noProjects = "当前筛选下没有可显示的项目或文件夹。"
    static let project = "项目", folder = "文件夹", arrow = "arrow.right", down = "chevron.up.chevron.down"
    static let preview = "预览写入范围", apply = "确认保存", applyAuto = "确认并开启自动同步"
    static let review = "核对写入规则", back = "返回修改", reload = "重新载入"
    static let savedRules = "指定的项目与文件夹", scope = "可能写入的日程"
    static let definition = "按目标日历列出可新建和已关联的任务。已关联日程包含过去或已完成的任务，仍可能更改标题或移入其他日历。最终以同步时核对的结果为准。"
    static let empty = "当前没有可新建或更新的排期。后续任务仍会使用这些规则。"
    static let titleWarning = "启用任务标题也会影响已关联的历史日程。请核对目标日历的共享范围。"
    static let width: CGFloat = 670, height: CGFloat = 500, targetWidth: CGFloat = 218
    static let line = 1
    static func sources(_ origins: Set<PlanOrigin>) -> String {
        PlanOrigin.allCases.filter(origins.contains).map(\.label).joined(separator: PlanCalendarLayout.separator)
    }
    static func matched(_ count: Int) -> String { "新增 \(count) 条同名匹配，已跳过重名和已指定项。" }
    static func retained(_ count: Int) -> String {
        "保留 \(count) 条未选来源或当前工作范围外的原规则。本次不同步这些项目，重新纳入范围后恢复使用。"
    }
    static func rows(_ count: CalendarWriteScope.Exposure) -> String {
        "可新建 \(count.new) 项，已关联 \(count.linked) 项"
    }
    static func details(_ count: CalendarWriteScope.Exposure) -> String {
        var parts = [String]()
        if count.historical > .zero { parts.append("过去或已完成 \(count.historical) 项") }
        if count.moving > .zero { parts.append("跨日历移动 \(count.moving) 项") }
        if count.pending > .zero { parts.append("待核对 \(count.pending) 项") }
        return parts.isEmpty ? "" : "关联中含" + parts.joined(separator: "、")
    }
}

struct CalendarWriteSettings: View {
    private typealias UI = CalendarWriteUI
    private enum Route: Identifiable {
        case editor, manage
        var id: Self { self }
    }

    @ObservedObject private var model: Workspace
    @ObservedObject private var sync: CalendarSyncController
    @UIState private var route: Route?

    init(model: Workspace) {
        self.model = model
        self.sync = model.calendarSync
    }

    var body: some View {
        PreferencesBlock(UI.title) {
            HStack {
                Text(sync.config.enabled ? (sync.config.automatic ? UI.automatic : UI.manual) : UI.off)
                Spacer()
                if sync.busy { ProgressView().controlSize(.small) }
                Button(UI.configure) { route = .editor }.disabled(sync.busy)
            }
            if sync.config.enabled {
                Text(UI.sources(sync.config.origins)).font(.callout)
                HStack {
                    Button(CalendarSyncPolicy.manage) { route = .manage }.disabled(sync.busy)
                    Spacer()
                    Button(UI.pause) { sync.pause() }
                }
            }
            Text(sync.config.enabled ? UI.inbound : UI.overview)
                .font(.callout).foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = sync.problem { Text(verbatim: problem).foregroundStyle(.red) }
            else if let message = sync.message { Text(verbatim: message).font(.callout) }
        }
        .sheet(item: $route) { page in
            switch page {
            case .editor: CalendarWriteEditor(model: model, sync: sync).paperTint()
            case .manage: CalendarSyncPanel(model: model).paperTint()
            }
        }
    }
}

private struct CalendarWriteEditor: View {
    private typealias UI = CalendarWriteUI
    private typealias Project = CalendarTaskProjection.Project
    private typealias Feed = CalendarBusyFeed

    /// Pin user intent to both the calendar grant and the visible plan snapshot.
    private struct Input {
        let version: UUID
        let revision: UUID
        let grant: Feed.Settings
        let omni: Bool
        let projects: [Project]
        var directory: CalendarWriteDirectory
    }

    private struct Review {
        let config: CalendarSyncConfig
        let retained: Int
        let scope: CalendarWriteScope
        let day: Date
        let zone: TimeZone
    }

    @ObservedObject var model: Workspace
    @ObservedObject var sync: CalendarSyncController
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft = CalendarSyncConfig()
    @UIState private var input: Input?
    @UIState private var query = ""
    @UIState private var assigned = false
    @UIState private var review: Review?
    @UIState private var notice: String?
    @UIState private var error: String?
    @UIState private var choice: CalendarWriteTarget?

    private var origins: Set<PlanOrigin> {
        Set(PlanOrigin.allCases.filter { $0 != .omniFocus || model.omniEnabled })
    }

    private var allOrigins: Binding<Bool> {
        Binding(get: { draft.origins == origins }, set: { draft.origins = $0 ? origins : [] })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .zero) {
            if let input {
                let projects = input.projects.filter { draft.origins.contains($0.origin) }
                if let review {
                    preview(review, projects: projects, directory: input.directory)
                } else {
                    controls(input.directory)
                    projectList(projects, directory: input.directory)
                }
            } else {
                Spacer()
                if error == nil { ProgressView().frame(maxWidth: .infinity) }
                Spacer()
            }
            Divider()
            footer
        }
        .frame(width: UI.width, height: UI.height)
        .mistSheet().foregroundStyle(Ink.primary)
        .task { if input == nil { load() } }
        .onChange(of: draft) { _, _ in error = nil }
        .sheet(item: $choice) { target in
            if let input {
                CalendarWriteTargetPicker(sync: sync, target: target, directory: input.directory,
                                          check: { try check(input) }, apply: assign).paperTint()
            }
        }
    }

    private func controls(_ directory: CalendarWriteDirectory) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            HStack {
                Text(UI.title).font(.title3.weight(.semibold))
                Spacer()
                Picker(UI.mode, selection: $draft.automatic) {
                    Text(UI.manual).tag(false)
                    Text(UI.automatic).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            HStack(spacing: PlannerLayout.gap) {
                Toggle(UI.allOrigins, isOn: allOrigins)
                ForEach(PlanOrigin.allCases) { origin in
                    Toggle(origin.label, isOn: Binding(get: { draft.origins.contains(origin) }, set: { selected in
                        if selected && origins.contains(origin) { draft.origins.insert(origin) }
                        else { draft.origins.remove(origin) }
                    }))
                    .disabled(!origins.contains(origin))
                    .help(origins.contains(origin) ? origin.label : UI.omniDisabled)
                }
            }.toggleStyle(.checkbox)
            HStack {
                Text(UI.destination)
                targetButton(nil, directory: directory)
                Spacer()
                Toggle(UI.titles, isOn: $draft.includeTitles).toggleStyle(.checkbox)
            }
            Text(UI.priority).font(.callout).foregroundStyle(Ink.secondary)
        }.padding(PlannerLayout.margin)
    }

    private func projectList(_ projects: [Project], directory: CalendarWriteDirectory) -> some View {
        let valid = PlanChoiceLayout.valid(query)
        let term = valid ? query.clean : ""
        let matches = projects.filter { item in
            (!assigned || draft.mappings[item.id] != nil) &&
            (term.isEmpty || item.fullName.localizedCaseInsensitiveContains(term))
        }
        return VStack(spacing: .zero) {
            HStack(spacing: MistLayout.interval) {
                PlanChoiceSearch(text: $query)
                Toggle(UI.assigned, isOn: $assigned).toggleStyle(.checkbox).fixedSize()
                Button(UI.matching) {
                    let additions = directory.matching(projects, existing: draft.mappings)
                    draft.mappings.merge(additions, uniquingKeysWith: { previous, _ in previous })
                    notice = UI.matched(additions.count)
                    query = ""
                    assigned = true
                }.help(UI.matchingHelp).disabled(projects.isEmpty || directory.targets.isEmpty)
            }.padding(.horizontal, PlannerLayout.margin).padding(.bottom, MistLayout.interval)
            Divider()
            PlanChoiceList(valid: valid, empty: matches.isEmpty, hint: UI.noProjects) {
                ForEach(matches) { project in
                    HStack(spacing: MistLayout.interval) {
                        VStack(alignment: .leading, spacing: MistLayout.compact) {
                            Text(verbatim: project.fullName).lineLimit(UI.line).truncationMode(.middle)
                                .help(Text(verbatim: project.fullName))
                            Text(project.origin.label + PlanCalendarLayout.separator + (project.isFolder ? UI.folder : UI.project))
                                .font(.caption).foregroundStyle(Ink.secondary)
                        }
                        Spacer()
                        targetButton(project, directory: directory)
                    }
                    .padding(.vertical, MistLayout.verticalInset)
                }
            }
        }
    }

    private func targetButton(_ project: Project?, directory: CalendarWriteDirectory) -> some View {
        let id: String? = if let project { draft.mappings[project.id] } else { draft.defaultCalendarID }
        let label = id.map { directory.labels[$0] ?? UI.unavailable } ?? (project == nil ? UI.skip : UI.inherit)
        return Button {
            choice = CalendarWriteTarget(project: project, current: id)
        } label: {
            HStack {
                Text(verbatim: label).lineLimit(UI.line).truncationMode(.middle)
                Spacer()
                Image(systemName: UI.down).font(.caption)
            }.frame(width: UI.targetWidth)
        }
        .help(Text(verbatim: label))
        .accessibilityLabel(Text(verbatim: (project?.fullName ?? UI.destination) + PlanCalendarLayout.separator + label))
    }

    private func preview(_ review: Review, projects: [Project], directory: CalendarWriteDirectory) -> some View {
        let config = review.config
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: MistLayout.interval) {
                Text(UI.review).font(.title3.bold())
                Text(UI.sources(config.origins))
                Text(config.automatic ? UI.autoHelp : UI.manualHelp)
                Text(config.includeTitles ? UI.disclose : UI.privateTitle)
                    .foregroundStyle(config.includeTitles ? PlanCalendarLayout.amber : Ink.secondary)
                Text(UI.inbound).font(.callout).foregroundStyle(Ink.secondary)
                if review.retained > .zero { Text(UI.retained(review.retained)).foregroundStyle(PlanCalendarLayout.amber) }
                Divider()
                Text(UI.scope).font(.headline)
                Text(UI.definition).font(.callout).foregroundStyle(Ink.secondary)
                if config.includeTitles, review.scope.targets.values.contains(where: { $0.historical > .zero }) {
                    Text(UI.titleWarning).font(.callout).foregroundStyle(PlanCalendarLayout.amber)
                }
                if review.scope.targets.isEmpty { Text(UI.empty) }
                ForEach(directory.targets) { target in
                    if let count = review.scope.targets[target.id] {
                        HStack {
                            Text(verbatim: target.label)
                            Spacer()
                            Text(UI.rows(count)).monospacedDigit()
                        }
                        let detail = UI.details(count)
                        if !detail.isEmpty {
                            Text(detail).font(.callout).foregroundStyle(PlanCalendarLayout.amber)
                        }
                    }
                }
                Divider()
                reviewRow(UI.destination, target: config.defaultCalendarID.flatMap { directory.labels[$0] } ?? UI.skip)
                Text(UI.savedRules).font(.headline)
                ForEach(projects.filter { config.mappings[$0.id] != nil }) { project in
                    if let id = config.mappings[project.id], let label = directory.labels[id] {
                        reviewRow(project.origin.label + PlanCalendarLayout.separator + project.fullName, target: label)
                    }
                }
            }.padding(PlannerLayout.margin)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func reviewRow(_ source: String, target: String) -> some View {
        HStack {
            Text(verbatim: source)
            Spacer()
            Image(systemName: UI.arrow).foregroundStyle(Ink.secondary)
            Text(verbatim: target).frame(width: UI.targetWidth, alignment: .trailing)
        }
    }

    private var footer: some View {
        HStack(spacing: MistLayout.interval) {
            if let error {
                Text(verbatim: error).font(.callout).foregroundStyle(.red).help(error)
            } else if let notice, review == nil {
                Text(notice).font(.callout).foregroundStyle(Ink.secondary)
            }
            Spacer(minLength: .zero)
            if sync.busy { ProgressView().controlSize(.small) }
            if review != nil {
                Button(UI.back) { review = nil; error = nil }.keyboardShortcut(.cancelAction)
                Button(draft.automatic ? UI.applyAuto : UI.apply) { apply() }
                    .mistPrimaryAction().disabled(sync.busy)
            } else {
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if input != nil {
                    Button(UI.preview) { prepare() }.mistPrimaryAction().disabled(sync.busy)
                } else if error != nil {
                    Button(UI.reload) { load() }.disabled(sync.busy)
                }
            }
        }
        .padding(.horizontal, PlannerLayout.margin)
        .frame(minHeight: PlanChoiceLayout.footerHeight)
    }

    private func load() {
        do {
            let grant = Feed.settings()
            guard grant.enabled, Feed.readable else { throw CalendarSyncPolicy.unavailable }
            let directory = try CalendarWriteDirectory(Feed.sources())
            let projection = try sync.projection(for: CalendarSyncConfig())
            var config = sync.config
            config.enabled = true
            config.origins.formIntersection(origins)
            input = Input(version: model.plans.generation, revision: sync.revision, grant: grant, omni: model.omniEnabled,
                          projects: projection.projects, directory: directory)
            draft = config
            notice = directory.targets.isEmpty ? UI.inactive : nil
            error = nil
        } catch { fail(error) }
    }

    private func check(_ input: Input) throws {
        guard sync.revision == input.revision, model.omniEnabled == input.omni,
              input.grant == Feed.settings(), Feed.readable else { throw CalendarSyncPolicy.changed }
        try model.plans.checkRevision(input.version)
    }

    private func assign(_ target: CalendarWriteTarget, id: String?, directory: CalendarWriteDirectory) {
        input?.directory = directory
        notice = nil
        if let project = target.project { draft.mappings[project.id] = id }
        else { draft.defaultCalendarID = id }
    }

    private func prepare() {
        guard let input else { return }
        do {
            try check(input)
            guard !draft.origins.isEmpty, draft.origins.isSubset(of: origins) else { throw Problem(UI.chooseOrigin) }
            let (config, retained) = try input.directory.prepare(draft, saved: sync.config, projects: input.projects)
            let projection = try sync.projection(for: config)
            let day = PlanPolicy.calendar.startOfDay(for: .now)
            let scope = try CalendarWriteScope(projection: projection, items: model.plans.items, config: config,
                                               directory: input.directory, snapshot: sync.writeReviewSnapshot(), day: day)
            try check(input)
            review = Review(config: config, retained: retained, scope: scope, day: day, zone: .current)
            notice = nil
            error = nil
        } catch { fail(error) }
    }

    private func apply() {
        guard let input, let review else { return }
        do {
            try check(input)
            let current = try CalendarWriteDirectory(Feed.sources())
            let currentRules = try current.prepare(draft, saved: sync.config, projects: input.projects)
            guard current.targets == input.directory.targets, review.zone == .current,
                  currentRules.config == review.config, PlanPolicy.calendar.isDateInToday(review.day)
            else { throw CalendarSyncPolicy.changed }
            try check(input)
            try review.scope.verify(sync.writeReviewSnapshot())
            try sync.configure(review.config, replacing: input.revision)
            dismiss()
        } catch { fail(error) }
    }

    private func fail(_ issue: Error) {
        error = (issue as? Problem)?.message ?? CalendarSyncPolicy.changed.message
        CalendarSyncPolicy.log.warning("Calendar mapping editor rejected stale or invalid rules")
    }
}
