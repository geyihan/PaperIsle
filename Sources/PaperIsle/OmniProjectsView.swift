import SwiftUI
import IsleCore
import OSLog

/// Project navigation is independent of the calendar's current period, source
/// and tag filters. Only local snapshots are used when expanding the outline.
struct OmniProjectsView: View {
    private typealias Index = OmniProjectIndex
    private enum UI {
        static let sidebar: CGFloat = 254, step: CGFloat = 14, maxSteps = 6
        static let height: CGFloat = 32, icon: CGFloat = 16, taskIndent: CGFloat = 18
        static let inset: CGFloat = 14, bar: CGFloat = 96, title: CGFloat = 19
        static let highlightDuration = Duration.seconds(3)
        static let all = "全部项目", documents = "关联文档", tasks = "任务"
        static let search = "搜索收件箱、文件夹或项目", clear = "清除搜索", noMatch = "没有匹配的项目"
        static let initial = "尚未读取项目", initialHint = "读取后，项目与任务会按 OmniFocus 的层级显示在这里。"
        static let scopeHint = "切换到「全部」查看其他任务。"
        static let noTasks = "当前范围没有任务", emptyHint = "空项目也可以关联文档。"
        static let cancelledOnly = "当前范围的任务均已取消"
        static let cancelledHint = "切换到「已取消」查看记录。取消项不计入项目进度。"
        static let inbox = "tray", folder = "folder", project = "list.bullet", group = "rectangle.stack"
        static let inboxHint = "尚未分配项目的 OmniFocus 任务。"
        static let noProjectHint = "未分配项目的任务请在收件箱查看。"
        static let create = "新建任务…", createIcon = "plus"
        static let createHint = "默认放入收件箱，也可以选择其他项目。"
        static let createProjectHint = "默认放入当前项目。"
        static let actions = "任务操作", menu = "ellipsis.circle"
        static let local = "本地详情…", sync = "编辑并同步…", child = "新建子任务…"
        static let refresh = "先刷新再编辑", protected = "已简化的标题仅供查看"
        static let end = " 完成", planned = " 计划", due = " 截止", unscheduled = "未排期"
        static let lineBreak = "\n"
        static let expand = "展开", collapse = "收起", progress = "项目进度"
        static let calculation = "排除取消项后，进度统计非临时的末级任务，包含未排期任务。分类数字也包含父任务。"
        static let unavailable = "项目无法显示", noProgress = "—"
        static let counter = "包含子文件夹和父任务，不含收件箱和取消项"
        static let removed = "原项目已移除，已返回全部项目。"
    }

    private struct Request: Equatable, Sendable {
        let version: UUID
        let selected: Index.Key?
        let scope: Index.Scope
        let folded: Set<Index.Key>
        let collapsed: Set<UUID>
        let query: String
        let day: Date
    }

    private struct Listing: Sendable {
        let index: Index
        let visible: [Index.Node]
        let current: Index.Node?
        let page: Index.Page
    }

    let model: Workspace
    @ObservedObject var store: PlanStore
    let edit: (PlanItem) -> Void
    let read: () -> Void
    let write: (OmniEditTarget) -> Void
    @Binding var reveal: UUID?
    var completion: OmniCompletionAccess = .disabled
    var toggleTask: ((PlanItem) -> Void)? = nil
    @UIState private var selection: Index.Key?
    @UIState private var scope: Index.Scope = .all
    @UIState private var folded = Set<Index.Key>()
    @UIState private var collapsed = Set<UUID>()
    @UIState private var query = ""
    @UIState private var documents = false
    @UIState private var rendered: Request?
    @UIState private var listing: Listing?
    @UIState private var issue: String?
    @UIState private var removed = false
    @UIState private var highlighted: UUID?

    var body: some View {
        Group {
            if let catalog = store.catalog {
                TimelineView(.everyMinute) { time in
                    let input = Request(version: store.generation, selected: selection, scope: scope, folded: folded,
                                        collapsed: collapsed, query: query,
                                        day: PlanPolicy.calendar.startOfDay(for: time.date))
                    workspace(input).task(id: input) { await load(input, catalog: catalog) }
                }
                .onChange(of: reveal, initial: true) { _, target in
                    guard let target else { return }
                    guard let item = store.items.first(where: { $0.id == target && !$0.missing }) else {
                        reveal = nil
                        return
                    }
                    // A new inbox task is intentionally absent from the project rollup.
                    // Reveal its actual container even with an active date or name filter.
                    selection = item.project.map { .project($0.id) } ?? .inbox
                    query = ""
                    scope = item.status.countsAsWork ? .all : .cancelled
                    documents = false
                    removed = false
                    folded.removeAll()
                    collapsed.removeAll()
                }
                .task(id: highlighted) {
                    guard let target = highlighted else { return }
                    do { try await Task.sleep(for: UI.highlightDuration) } catch { return }
                    if highlighted == target { highlighted = nil }
                }
                .onDisappear { reveal = nil }
                .onAppear {
                    if catalog.projects.isEmpty && selection == nil { selection = .inbox }
                }
            } else {
                VStack(spacing: UI.inset) {
                    Image(systemName: UI.folder).font(.largeTitle).foregroundStyle(Ink.accent)
                    Text(UI.initial).font(.headline)
                    Text(UI.initialHint).foregroundStyle(Ink.secondary)
                    Button(PlannerLayout.read, action: read).mistPrimaryAction()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Ink.sheet)
    }

    private func workspace(_ input: Request) -> some View {
        HStack(spacing: .zero) {
            VStack(spacing: MistLayout.interval) {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.secondary)
                    TextField(UI.search, text: $query).textFieldStyle(.plain)
                    if !query.isEmpty { IconButton("xmark.circle.fill", UI.clear) { query = "" } }
                }
                .padding(.horizontal, MistLayout.interval).frame(height: UI.height)
                .background(Ink.sheet, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                .overlay { RoundedRectangle(cornerRadius: ControlLayout.radius).strokeBorder(Ink.edge) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MistLayout.compact) {
                        if let listing {
                            nodeRow(nil)
                            ForEach(listing.visible) { node in nodeRow(node) }
                            if listing.visible.isEmpty {
                                Text(UI.noMatch).font(.callout).foregroundStyle(Ink.secondary).padding(UI.inset)
                            }
                        }
                    }
                }
            }
            .padding(MistLayout.interval).frame(width: UI.sidebar).background(Ink.sidebar)
            Divider()
            Group {
                if let issue {
                    BlankState(symbol: "exclamationmark.circle", title: UI.unavailable, detail: issue)
                } else if let listing {
                    detail(listing).disabled(input != rendered)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func nodeRow(_ node: Index.Node?) -> some View {
        let selected = node?.id == selection
        let title = node?.name ?? UI.all
        let isFolded = node.map { folded.contains($0.id) } ?? false
        let symbol: String
        switch node?.id {
        case .inbox: symbol = UI.inbox
        case .folder: symbol = UI.folder
        case .project: symbol = UI.project
        case nil: symbol = UI.group
        }
        return HStack(spacing: MistLayout.verticalInset) {
            if let node, node.hasChildren, query.clean.isEmpty {
                disclosure(isFolded, name: title) { toggle(node.id, in: $folded) }
            } else {
                Color.clear.frame(width: UI.icon)
            }
            Button {
                removed = false
                selection = node?.id
                if selection == .inbox { documents = false }
            } label: {
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: symbol).frame(width: UI.icon)
                    Text(verbatim: title).lineLimit(1).fontWeight(selected ? .semibold : .regular)
                    Spacer(minLength: .zero)
                    if let node {
                        Text(node.count.formatted()).monospacedDigit().font(.caption).fixedSize()
                    }
                }
                .foregroundStyle(selected ? Ink.accent : Ink.primary)
                .frame(height: UI.height).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(node?.path ?? UI.counter)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .padding(.leading, MistLayout.verticalInset + CGFloat(min(node?.depth ?? .zero, UI.maxSteps)) * UI.step)
        .padding(.trailing, MistLayout.interval)
        .background(selected ? Ink.selected : Color.clear, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
    }

    private func disclosure(_ isFolded: Bool, name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: isFolded ? "chevron.right" : "chevron.down")
                .font(.caption.weight(.medium)).foregroundStyle(Ink.secondary)
                .frame(width: UI.icon, height: UI.height).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel((isFolded ? UI.expand : UI.collapse) + name)
    }

    private func toggle<T: Hashable>(_ key: T, in set: Binding<Set<T>>) {
        if set.wrappedValue.remove(key) == nil { set.wrappedValue.insert(key) }
    }

    private func detail(_ data: Listing) -> some View {
        let page = data.page
        let inbox = data.current?.id == .inbox
        let subtitle = inbox ? UI.inboxHint : data.current?.path ?? UI.noProjectHint
        return VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack(spacing: UI.inset) {
                VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                    Text(verbatim: data.current?.name ?? UI.all).font(.system(size: UI.title, weight: .semibold))
                        .lineLimit(1).accessibilityAddTraits(.isHeader)
                    Text(verbatim: removed ? UI.removed : subtitle)
                        .font(.callout).foregroundStyle(Ink.secondary).lineLimit(1)
                        .truncationMode(.middle).help(subtitle)
                }
                Spacer(minLength: .zero)
                progress(page)
                if !inbox {
                    Button(documents ? UI.tasks : UI.documents) { documents.toggle() }.fixedSize()
                }
                if store.catalog?.supportsWriting == true && !model.omniRefresh.requiresRefresh {
                    Button { write(.create(project: projectID)) } label: {
                        Label(UI.create, systemImage: UI.createIcon)
                    }
                    .fixedSize().help(projectID == nil ? UI.createHint : UI.createProjectHint)
                } else {
                    Button(UI.refresh, action: read).fixedSize().help(OmniWritePolicy.refresh.message)
                }
            }
            if documents && !inbox {
                Divider()
                OmniProjectDocuments(model: model, store: store, projectIDs: page.projectIDs,
                                     editableProject: projectID)
                    .id(data.current?.id)
            } else {
                ViewThatFits(in: .horizontal) {
                    scopeStrip(page)
                    ScrollView(.horizontal) { scopeStrip(page) }.frame(height: PlannerLayout.stripHeight)
                }
                Divider()
                if page.rows.isEmpty {
                    let hint = inbox ? UI.inboxHint : projectID == nil ? UI.noProjectHint : UI.emptyHint
                    let cancelledOnly = scope == .all && page.hasCancelled
                    BlankState(symbol: inbox ? UI.inbox : UI.project,
                               title: cancelledOnly ? UI.cancelledOnly : UI.noTasks,
                               detail: cancelledOnly ? UI.cancelledHint : (scope == .all ? hint : UI.scopeHint))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: .zero) {
                                ForEach(page.rows) { row in taskRow(row).id(row.id) }
                            }
                        }
                        .task(id: reveal.flatMap { target in
                            rendered?.version == store.generation && rendered?.selected == selection &&
                                rendered?.scope == scope && rendered?.collapsed.isEmpty == true ? target : nil
                        }) {
                            guard let target = reveal, rendered?.collapsed.isEmpty == true,
                                  page.rows.contains(where: { $0.id == target }) else { return }
                            await Task.yield()
                            guard !Task.isCancelled, reveal == target, rendered?.version == store.generation,
                                  rendered?.selected == selection, rendered?.scope == scope else { return }
                            proxy.scrollTo(target, anchor: .center)
                            highlighted = target
                            reveal = nil
                        }
                    }.id(data.current?.id)
                }
            }
        }
        .padding(UI.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func scopeStrip(_ page: Index.Page) -> some View {
        HStack(spacing: MistLayout.gap) {
            ForEach(page.scopes(selected: scope), id: \.self) { option in
                Button { scope = option } label: {
                    HStack(spacing: MistLayout.gap) {
                        Text(option.rawValue)
                        Text((page.counts[option] ?? .zero).formatted()).monospacedDigit()
                    }
                    .foregroundStyle(option == scope ? Ink.accent : Ink.secondary)
                    .fontWeight(option == scope ? .semibold : .regular)
                    .padding(.horizontal, MistLayout.interval).frame(height: PlannerLayout.stripHeight)
                    .background(option == scope ? Ink.selected : Color.clear,
                                in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(option == scope ? .isSelected : [])
            }
        }.fixedSize()
    }

    private var projectID: String? {
        if case let .project(id) = selection { return id }
        return nil
    }

    private func progress(_ page: Index.Page) -> some View {
        let fraction = page.total > .zero ? Double(page.finished) / Double(page.total) : nil
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(page.total > .zero ? "\(page.finished)/\(page.total)" : UI.progress)
                Spacer()
                Text(fraction?.formatted(.percent.precision(.fractionLength(.zero))) ?? UI.noProgress)
            }.font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
            ProgressView(value: fraction ?? .zero).tint(Ink.completion).progressViewStyle(.linear)
        }
        .frame(width: UI.bar).help(UI.calculation).accessibilityLabel(UI.progress)
    }

    private func taskRow(_ row: Index.Row) -> some View {
        let item = row.item
        let title = item.title
        let timing = timestamp(row)
        let mark = PlanCalendarMark(item: item, today: rendered?.day ?? .now,
                                    completion: toggleTask == nil ? .disabled : completion)
        return HStack(spacing: MistLayout.verticalInset) {
            if row.hasChildren {
                disclosure(collapsed.contains(row.id), name: title) { toggle(row.id, in: $collapsed) }
            } else { Color.clear.frame(width: UI.icon) }
            PlanTaskStatusButton(mark: mark, edit: { edit(item) }, toggle: { toggleTask?(item) })
            Button { edit(item) } label: {
                HStack(alignment: .firstTextBaseline, spacing: MistLayout.interval) {
                    VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                        HStack(alignment: .firstTextBaseline, spacing: MistLayout.gap) {
                            Text(verbatim: title).lineLimit(2).multilineTextAlignment(.leading)
                                .fontWeight(row.hasChildren ? .semibold : .regular)
                                .foregroundStyle(item.status == .cancelled ? Ink.secondary : Ink.primary)
                            if let marker = mark.marker, marker != .group || !row.hasChildren {
                                Text(marker.rawValue).font(.caption).foregroundStyle(Ink.secondary).fixedSize()
                            }
                        }
                        if projectID == nil, let project = item.project {
                            Text(verbatim: project.fullName).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(Ink.secondary).font(.caption)
                        }
                    }
                    Spacer()
                    Text(verbatim: timing).font(.callout).foregroundStyle(Ink.secondary)
                        .multilineTextAlignment(.trailing).fixedSize()
                }
                .padding(.vertical, MistLayout.interval)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(title).accessibilityLabel(title + PlanPolicy.separator + item.status.label)
                .accessibilityValue(timing)
            Menu { taskActions(row, mark: mark) } label: { Image(systemName: UI.menu) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(UI.actions).accessibilityLabel(title + PlanPolicy.separator + UI.actions)
        }
        .contextMenu { taskActions(row, mark: mark) }
        .padding(.leading, CGFloat(min(UI.maxSteps, row.depth)) * UI.taskIndent)
        .background(highlighted == row.id ? Ink.selected : Color.clear,
                    in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .accessibilityAddTraits(highlighted == row.id ? .isSelected : [])
    }

    @ViewBuilder private func taskActions(_ row: Index.Row, mark: PlanCalendarMark) -> some View {
        if let toggleTask, mark.canToggle {
            Button(mark.toggleLabel) { toggleTask(row.item) }
        }
        Button(UI.local) { edit(row.item) }
        Divider()
        if mark.marker == .past {
            Text(OmniCompletionAccess.history.message)
        } else if store.catalog?.supportsWriting == true && !model.omniRefresh.requiresRefresh {
            if let id = row.item.remoteID, store.catalog?.displayOnly?.contains(id) == true {
                Text(UI.protected).help(OmniWritePolicy.protectedTitle.message)
            }
            Button(UI.sync) { write(.edit(row.item)) }.disabled(!row.editable)
            Button(UI.child) { write(.child(row.item)) }.disabled(!row.canAddChild)
        } else {
            Button(UI.refresh, action: read).help(OmniWritePolicy.refresh.message)
        }
    }

    private func timestamp(_ row: Index.Row) -> String {
        let item = row.item
        if item.status == .cancelled { return item.status.label }
        if item.status == .done { return item.completed.map { $0.formatted(Desktop.dateFormat) + UI.end } ?? item.status.label }
        let due = item.due.map { $0.formatted(Desktop.dateFormat) + UI.due }
        guard let schedule = row.schedule else { return due ?? UI.unscheduled }
        if schedule.inherited {
            return [due, schedule.label].compactMap { $0 }.joined(separator: UI.lineBreak)
        }
        return schedule.label + UI.planned
    }

    private func load(_ request: Request, catalog: OmniCatalog) async {
        let cached = rendered?.version == request.version ? listing?.index : nil
        let items = store.items
        let job = Task.detached(priority: .userInitiated) {
            let index = try cached ?? Index(catalog: catalog, items: items)
            let visible = try index.visibleNodes(collapsed: request.folded, query: request.query)
            let current = request.selected.flatMap { id in index.nodes.first { $0.id == id } }
            let page = try index.page(selection: current?.id, scope: request.scope,
                                      collapsed: request.collapsed, now: request.day)
            return Listing(index: index, visible: visible, current: current, page: page)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, store.generation == request.version else { return }
            if request.selected != nil, result.current == nil {
                selection = nil
                removed = true
            }
            listing = result
            rendered = request
            issue = nil
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            Desktop.log.warning("Rejected project outline or search request")
            issue = error.localizedDescription
        }
    }
}
