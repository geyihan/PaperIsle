import SwiftUI
import IsleCore
import OSLog

extension OmniProjectIndex {
    enum CreationLocation: Equatable, Sendable {
        case visible
        case expand(Set<UUID>)
        case outside
    }

    /// Filtered lists retain every match and reveal the target's path in the
    /// view. Only the full outline omits folded descendants from page.rows.
    func locateCreated(_ id: UUID, page: Page, selection: Key?, scope: Scope,
                       collapsed: Set<UUID>, now: Date) throws -> CreationLocation {
        try Task.checkCancellation()
        if page.rows.contains(where: { $0.id == id }) { return .visible }
        guard scope == .all, !collapsed.isEmpty else { return .outside }
        let rows = try self.page(selection: selection, scope: scope, collapsed: [], now: now,
                                 projectFolderID: page.projectFolderID).rows
        guard let position = rows.firstIndex(where: { $0.id == id }) else { return .outside }
        var next = collapsed
        var depth = rows[position].depth
        for parent in rows[..<position].reversed() {
            guard depth > .zero else { break }
            try Task.checkCancellation()
            if parent.depth < depth {
                next.remove(parent.id)
                depth = parent.depth
            }
        }
        return next == collapsed ? .outside : .expand(next)
    }
}

/// Project navigation is independent of the calendar's current period, source
/// and tag filters. Only local snapshots are used when expanding the outline.
struct OmniProjectsView: View {
    private typealias Index = OmniProjectIndex
    private enum UI {
        static let back = "返回工作台", navigation = "客户工作台分区"
        static let reload = "重新载入本机计划", changed = "计划存档已变化或无法核对，已停止显示旧的客户资料。"
        static let sidebar: CGFloat = 254, step: CGFloat = 14, maxSteps = 6
        static let height: CGFloat = 32, icon: CGFloat = 16, taskIndent: CGFloat = 18
        static let entryGutter: CGFloat = 11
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
        static let create = "新建任务", createIcon = "plus"
        static let createHint = "可选择范围内的项目。允许使用收件箱时，未选项目的任务放入收件箱。"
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
        static let removed = "原文件夹或项目已失效"
        static let chooseAgain = "请从左侧重新选择。不会自动切换到其他项目。"
        static let reset = "查看全部项目"
        static let progressSize = CGSize(width: 398, height: 304)
        static let pendingHelp = "包含已逾期、今日截止和今日计划。同一任务只计一次。"
        static let overdueHelp = "已超过截止时间且尚未完成的任务，包含在今日待办中。"
        static let noProjects = "当前范围内，此文件夹下没有可用项目。"
        static let folderCalendar = "日历", folderToday = "今日任务", folderReport = "工作日报"
        static let open = "打开"
        static let calendarIcon = "calendar", todayIcon = "checklist", reportIcon = "doc.text"
        static func projectCount(_ count: Int) -> String { "项目进度 · \(count.formatted())" }
        static func fraction(_ finished: Int, _ total: Int) -> String { "\(finished)/\(total)" }
    }

    private struct Request: Equatable, Sendable {
        let version: UUID
        let selected: Index.Key?
        let sources: CustomerSources
        let projectFolderID: String?
        let scope: Index.Scope
        let folded: Set<Index.Key>
        let collapsed: Set<UUID>
        let query: String
        let clock: UUID
        let zone: TimeZone
        var sourceFolderID: String? {
            if case .folder(let id) = selected { return id }
            return projectFolderID
        }
        var customer: CustomerWorkbenchKey? {
            guard case .folder(let id) = selected else { return nil }
            return CustomerWorkbenchKey(version: version, folderID: id, sources: sources, zone: zone, clock: clock)
        }
        var location: CustomerWorkbenchLocation {
            CustomerWorkbenchLocation(folderID: sourceFolderID, sources: sources)
        }
    }

    private struct Listing: Sendable {
        let index: Index
        let visible: [Index.Node]
        let current: Index.Node?
        let page: Index.Page?
        let workbench: CustomerWorkbench?
        let day: Date
    }

    private struct Creation: Equatable {
        let id: UUID
        let request: Request
        let pane: CustomerWorkbenchPane
    }

    let model: Workspace
    @ObservedObject var store: PlanStore
    let edit: (PlanItem) -> Void
    let read: () -> Void
    let write: (OmniEditTarget) -> Void
    @Binding var reveal: UUID?
    var completion: OmniCompletionAccess = .disabled
    var toggleTask: ((PlanItem) -> Void)? = nil
    var initialFolderID: String? = nil
    var initialProjectID: String? = nil
    var initialSources: CustomerSources = .omni
    var openFolder: ((String, OmniFolderDestination, CustomerSources) -> Void)? = nil
    var createdID: UUID? = nil
    var creationVisibility: ((UUID, Bool) -> Void)? = nil
    var sourcesChanged: ((CustomerSources) -> Void)? = nil
    var folderChanged: ((String?) -> Void)? = nil
    var detailed: ((OmniEditTarget) -> Void)? = nil
    var deliver: ((OmniTodayIndex.Filter) -> Void)? = nil
    @Environment(\.inlineTask) private var inline
    @Environment(\.projectHeadingAccess) private var headingAccess
    @UIState private var initialized = false
    @UIState private var clock = UUID()
    @UIState private var selection: Index.Key?
    @UIState private var sources: CustomerSources = .omni
    @UIState private var projectFolderID: String?
    @UIState private var scope: Index.Scope = .all
    @UIState private var folded = Set<Index.Key>()
    @UIState private var collapsed = Set<UUID>()
    @UIState private var query = ""
    @UIState private var pane = CustomerWorkbenchPane.tasks
    @UIState private var expired: UUID?
    @UIState private var rendered: Request?
    @UIState private var listing: Listing?
    @UIState private var issue: (request: Request, message: String)?
    @UIState private var showingProgress = false
    @UIState private var highlighted: UUID?
    @UIState private var located: UUID?
    let triage: (OmniInboxQueue) -> Void
    @UIState private var triageIssue: String?

    private var request: Request {
        Request(version: store.generation, selected: initialized ? selection : (initialProjectID.map(Index.Key.project) ?? initialFolderID.map(Index.Key.folder)),
                sources: initialized ? sources : (initialFolderID == nil ? .omni : initialSources),
                projectFolderID: projectFolderID,
                scope: scope, folded: folded, collapsed: collapsed, query: query, clock: clock, zone: .current)
    }

    var body: some View {
        Group {
            if expired == store.generation || store.issue != nil {
                VStack(spacing: UI.inset) {
                    Text(store.issue ?? UI.changed).foregroundStyle(Ink.secondary)
                    Button(UI.reload) {
                        guard !model.inProgress else { return }
                        store.reload()
                        if store.issue == nil { expired = nil }
                    }
                }
            } else if let catalog = store.catalog {
                let input = request
                workspace(input)
                .task(id: input) { await load(input, catalog: catalog) }
                .task(id: input.sourceFolderID == nil ? nil : input.version) {
                    guard input.sourceFolderID != nil else { return }
                    do { try await store.monitorRevision(input.version) }
                    catch {
                        guard !Task.isCancelled, store.generation == input.version else { return }
                        expired = input.version
                        showingProgress = false
                        Desktop.log.warning("Stopped showing an outdated customer workspace")
                    }
                }
                .onChange(of: reveal, initial: true) { _, target in
                    guard let target else { return }
                    guard let item = store.items.first(where: { $0.id == target && !$0.missing }) else {
                        reveal = nil
                        return
                    }
                    // A new inbox task is intentionally absent from the project rollup.
                    // Reveal its actual container even with an active date or name filter.
                    select(item.project.map { .project($0.id) } ?? .inbox, fromDirectory: false)
                    query = ""
                    scope = item.status.countsAsWork ? .all : .cancelled
                    pane = .tasks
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
                    guard !initialized else { return }
                    if let initialProjectID { select(.project(initialProjectID)) }
                    else if let initialFolderID { select(.folder(initialFolderID)) }
                    else {
                        let showInbox = catalog.projects.isEmpty && store.preferences.workScope.includedFolders.isEmpty
                        select(showInbox ? .inbox : nil)
                    }
                }
            } else {
                VStack(spacing: UI.inset) {
                    Image(systemName: UI.folder).font(.largeTitle).foregroundStyle(Ink.accent)
                    Text(request.selected == nil ? UI.initial : UI.removed).font(.headline)
                    Text(UI.initialHint).foregroundStyle(Ink.secondary)
                    Button(PlannerLayout.read, action: read).mistPrimaryAction()
                }
                .task(id: createdID) {
                    if let createdID { finishCreation(createdID, visible: false) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Ink.sheet)
        .alert("无法分拣收件箱", isPresented: Binding(get: { triageIssue != nil },
            set: { if !$0 { triageIssue = nil } })) {
                Button("关闭", role: .cancel) {}
        } message: { Text(triageIssue ?? "") }
        .onChange(of: request.location, initial: true) { _, value in
            showingProgress = false
            folderChanged?(value.folderID)
            sourcesChanged?(value.sources)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clock = UUID() }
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
                        if let listing, rendered?.sources == input.sources, rendered?.version == input.version,
                           input.sources != .all || rendered?.sourceFolderID == input.sourceFolderID {
                            nodeRow(nil)
                            ForEach(listing.visible) { node in nodeRow(node) }
                            if listing.visible.isEmpty {
                                Text(UI.noMatch).font(.callout).foregroundStyle(Ink.secondary).padding(UI.inset)
                            }
                        }
                    }
                }
            }
            .padding(MistLayout.interval).frame(width: UI.sidebar).background(Ink.sidebar).disabled(inline != nil)
            Divider()
            ScrollViewReader { proxy in
                let target = creation(for: input)
                Group {
                    if let issue, issue.request == input {
                        BlankState(symbol: "exclamationmark.circle", title: UI.unavailable, detail: issue.message)
                    } else if let listing, rendered?.selected == input.selected, rendered?.version == input.version,
                              rendered?.sources == input.sources, rendered?.projectFolderID == input.projectFolderID {
                        if let page = listing.page {
                            detail(listing, page: page, proxy: proxy).disabled(input != rendered)
                        } else {
                            VStack(spacing: UI.inset) {
                                Text(store.preferences.workScope.active ? CustomerUI.outOfScope : UI.removed).font(.headline)
                                Text(UI.chooseAgain).foregroundStyle(Ink.secondary)
                                Button(UI.reset) { select(nil); scope = .all; pane = .tasks; query = "" }
                            }
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .task(id: target) {
                    if let target { await locateCreation(target, proxy: proxy) }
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
            Button { select(node?.id) } label: {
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

    private func select(_ key: Index.Key?, fromDirectory: Bool = true) {
        let previous = request
        var context: String?
        if !initialized, let initialFolderID, key == .folder(initialFolderID) {
            sources = initialSources
        } else if let folder = previous.sourceFolderID, case .project(let id) = key,
                  previous.location.contains(id, catalog: store.catalog) {
            // The current catalog is authoritative even while a search is
            // pending or an edited parent has just changed the store revision.
            context = folder
        } else if !fromDirectory || key != previous.sourceFolderID.map(Index.Key.folder) {
            sources = .omni
        }
        projectFolderID = context
        initialized = true
        showingProgress = false
        selection = key
        pane = pane.selecting(key)
        if case .folder = key {
            scope = .all
        } else if scope == .pending || scope == .overdue { scope = .all }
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

    private func creation(for input: Request) -> Creation? {
        guard let createdID, located != createdID, (issue?.request ?? rendered) == input else { return nil }
        return Creation(id: createdID, request: input, pane: pane)
    }

    private func finishCreation(_ id: UUID, visible: Bool) {
        guard !Task.isCancelled, createdID == id, located != id else { return }
        located = id
        highlighted = visible ? id : nil
        Desktop.log.debug("Project creation visible=\(visible)")
        creationVisibility?(id, visible)
    }

    private func locateCreation(_ target: Creation, proxy: ScrollViewProxy) async {
        guard creation(for: request) == target else { return }
        guard issue == nil, let listing, let page = listing.page else {
            finishCreation(target.id, visible: false)
            return
        }
        let input = target.request
        let worker = Task.detached(priority: .userInitiated) {
            try listing.index.locateCreated(target.id, page: page, selection: input.selected,
                                            scope: input.scope, collapsed: input.collapsed, now: listing.day)
        }
        do {
            let destination = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                    onCancel: { worker.cancel() })
            guard !Task.isCancelled, creation(for: request) == target else { return }
            switch destination {
            case .expand(let next):
                // Wait for the newly expanded page before scrolling.
                collapsed = next
            case .visible:
                if pane != .tasks { pane = .tasks; return }
                await Task.yield()
                guard !Task.isCancelled, creation(for: request) == target else { return }
                proxy.scrollTo(target.id, anchor: .center)
                finishCreation(target.id, visible: true)
            case .outside:
                finishCreation(target.id, visible: false)
            }
        } catch is CancellationError {} catch {
            guard creation(for: request) == target else { return }
            Desktop.log.warning("Failed to locate created project task")
            finishCreation(target.id, visible: false)
        }
    }

    private func addButton(_ data: Listing, page: Index.Page) -> some View {
        let folder: String? = {
            if case .folder(let id) = data.current?.id { return id }
            return nil
        }()
        let unavailable = folder != nil && page.projectIDs.isEmpty
        let hint = folder != nil ? (unavailable ? UI.noProjects : CustomerUI.pickProject) :
            (projectID == nil ? UI.createHint : UI.createProjectHint)
        let target: OmniEditTarget
        if let id = folder ?? (projectID == nil ? nil : projectFolderID) {
            target = .scheduled(project: projectID, tag: nil, planned: nil, folderID: id, requireProject: true)
        } else { target = .create(project: projectID) }
        return Button {
            guard selection == data.current?.id, rendered == request, !unavailable else { return }
            pane = .tasks
            write(target)
        } label: {
            Label(UI.create, systemImage: UI.createIcon)
        }
        .fixedSize().disabled(unavailable).help(hint).accessibilityHint(hint)
        .contextMenu {
            if let detailed {
                Button(InlinePlanUI.detail) {
                    guard selection == data.current?.id, rendered == request, !unavailable else { return }
                    detailed(target)
                }
            }
        }
    }

    private func detail(_ data: Listing, page: Index.Page, proxy: ScrollViewProxy) -> some View {
        let inbox = data.current?.id == .inbox
        let subtitle = inbox ? UI.inboxHint : data.current?.path ?? UI.noProjectHint
        return VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            HStack(spacing: UI.inset) {
                VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                    Text(verbatim: data.current?.name ?? UI.all).font(.system(size: UI.title, weight: .semibold))
                        .lineLimit(1).accessibilityAddTraits(.isHeader)
                    Text(verbatim: subtitle)
                        .font(.callout).foregroundStyle(Ink.secondary).lineLimit(1)
                        .truncationMode(.middle).help(subtitle)
                }
                Spacer(minLength: .zero)
                if let key = data.current?.id, key != .inbox, model.omniEnabled {
                    OmniWindowFocusButton(model: model, key: key)
                        .disabled(rendered != request || inline != nil)
                    if let customer = briefingScope(key, page: page) {
                        CustomerBriefingButton(model: model, customer: customer)
                            .labelStyle(.iconOnly)
                            .disabled(rendered != request || inline != nil || model.omniRefresh.requiresRefresh)
                    }
                }
                progress(total: page.total, finished: page.finished)
                if inbox, model.omniEnabled {
                    Button("逐项分拣…") {
                        guard rendered == request, selection == .inbox else { return }
                        do {
                            triage(try OmniInboxQueue(visible: page.rows.filter(\.editable).map(\.item),
                                                      version: store.generation, store: store))
                        } catch { triageIssue = error.localizedDescription }
                    }.disabled(rendered != request || page.rows.isEmpty || model.omniRefresh.requiresRefresh)
                }
                if case .project(let id) = data.current?.id, let deliver {
                    Button {
                        guard selection == data.current?.id, rendered == request else { return }
                        deliver(.init(project: .project(id), folderID: page.projectFolderID, sources: page.sources))
                    } label: {
                        Label(DeliveryUI.title, systemImage: DeliveryUI.icon)
                    }.labelStyle(.iconOnly).help(DeliveryUI.title).disabled(model.omniRefresh.requiresRefresh)
                }
                if !inbox, page.progress == nil {
                    Button(pane == .documents ? UI.tasks : UI.documents) {
                        pane = pane == .documents ? .tasks : .documents
                    }.fixedSize()
                }
                if store.catalog?.supportsWriting == true && !model.omniRefresh.requiresRefresh {
                    addButton(data, page: page)
                } else {
                    Button(UI.refresh, action: read).fixedSize().help(OmniWritePolicy.refresh.message)
                }
            }.disabled(inline != nil)
            if case .folder(let id) = data.current?.id, let progress = page.progress {
                folderActions(id, projects: progress).disabled(inline != nil)
                Picker(UI.navigation, selection: $pane) {
                    ForEach(CustomerWorkbenchPane.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).disabled(inline != nil)
                .onChange(of: pane) { _, value in
                    if value != .tasks { scope = .all }
                }
            } else if let folder = page.projectFolderID {
                HStack(spacing: MistLayout.interval) {
                    Button(UI.back) {
                        guard rendered == request, request.sourceFolderID == folder else { return }
                        select(.folder(folder))
                    }
                    sourcePicker
                }.controlSize(.small).disabled(inline != nil)
            }
            if pane.usesWorkbench, let board = data.workbench, let key = rendered?.customer {
                CustomerWorkbenchView(model: model, store: store, key: key, board: board, projectIDs: page.projectIDs,
                                      pane: $pane, selectProject: { id in
                    guard request == rendered, request.customer == key,
                          data.index.contains(projectID: id, in: key.folderID) else { return }
                    select(.project(id))
                    scope = .all
                    query = ""
                    folded.removeAll()
                }, edit: edit)
                .id(key.folderID)
            } else if pane == .documents && !inbox {
                Divider()
                OmniProjectDocuments(model: model, store: store, projectIDs: page.projectIDs,
                                     editableProject: projectID, sources: page.sources, projectFolderID: page.projectFolderID,
                                     customer: rendered?.customer?.folderID, edit: edit, selectProject: { id in
                    guard rendered == request, page.projectIDs.contains(id) else { return }
                    select(.project(id))
                    pane = .tasks
                    scope = .all
                    query = ""
                    folded.removeAll()
                }).id(data.current?.id)
            } else {
                if page.progress != nil {
                    folderStrip(page).disabled(inline != nil)
                } else {
                    ScrollView(.horizontal) { scopeStrip(page).disabled(inline != nil) }.frame(height: PlannerLayout.stripHeight)
                }
                Divider()
                if page.rows.isEmpty && inline == nil {
                    let hint = inbox ? UI.inboxHint : page.progress?.isEmpty == true ? UI.noProjects :
                        data.current == nil ? UI.noProjectHint : UI.emptyHint
                    let cancelledOnly = scope == .all && page.hasCancelled
                    BlankState(symbol: inbox ? UI.inbox : UI.project,
                               title: cancelledOnly ? UI.cancelledOnly : UI.noTasks,
                               detail: cancelledOnly ? UI.cancelledHint : (scope == .all ? hint : UI.scopeHint))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: .zero) {
                            taskRows(page)
                            if let inline, inline.entry.anchor == nil {
                                let previous = rendered == request ? page.insertionPredecessor(in: scope) : nil
                                InlineTaskRow(inline, step: UI.taskIndent, previous: previous)
                                    .padding(.leading, UI.entryGutter).id(inline.entry.id)
                            }
                        }
                    }
                    .task(id: inline?.entry.id) {
                        guard let entry = inline?.entry else { return }
                        await Task.yield()
                        if !Task.isCancelled { proxy.scrollTo(entry.anchor ?? entry.id, anchor: .center) }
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
                    .id(data.current?.id)
                    .id(rendered?.scope)
                }
            }
        }
        .padding(UI.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var sourcePicker: some View {
        Picker(CustomerUI.sources, selection: $sources) {
            ForEach(CustomerSources.allCases) { value in Text(value.label).tag(value) }
        }
        .labelsHidden().pickerStyle(.segmented).fixedSize().help(CustomerUI.sourceHelp)
    }

    private func folderActions(_ id: String, projects: ArraySlice<Index.ProjectProgress>) -> some View {
        HStack(spacing: MistLayout.interval) {
            sourcePicker
            Button(UI.projectCount(projects.count)) { showingProgress.toggle() }
                .disabled(projects.isEmpty)
                .help(projects.isEmpty ? UI.noProjects : UI.calculation)
                .popover(isPresented: $showingProgress) {
                    ScrollView {
                        LazyVStack(spacing: MistLayout.compact) {
                            ForEach(projects) { project in
                                Button {
                                    guard selection == .folder(id), request == rendered else { return }
                                    select(project.node.id)
                                    scope = .all
                                    pane = .tasks
                                    query = ""
                                    folded.removeAll()
                                } label: {
                                    HStack(spacing: MistLayout.interval) {
                                        Text(verbatim: project.node.path).lineLimit(2)
                                            .truncationMode(.middle).multilineTextAlignment(.leading)
                                        Spacer(minLength: .zero)
                                        progress(total: project.total, finished: project.finished)
                                    }
                                    .padding(MistLayout.gap)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).help(project.node.path)
                                .accessibilityLabel(Text(verbatim: project.node.path))
                                .accessibilityValue(UI.fraction(project.finished, project.total))
                            }
                        }.padding(MistLayout.interval)
                    }
                    .frame(width: UI.progressSize.width, height: UI.progressSize.height)
                }
            Spacer(minLength: .zero)
            if let openFolder {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: MistLayout.gap) { destinations(id, open: openFolder) }.fixedSize()
                    HStack(spacing: MistLayout.gap) { destinations(id, open: openFolder) }.labelStyle(.titleOnly).fixedSize()
                    Menu(UI.open) { destinations(id, open: openFolder) }.fixedSize()
                }
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private func destinations(_ id: String, open: @escaping (String, OmniFolderDestination, CustomerSources) -> Void) -> some View {
        folderAction(UI.folderCalendar, icon: UI.calendarIcon, folder: id, destination: .calendar, open: open)
        folderAction(GanttUI.title, icon: GanttUI.icon, folder: id, destination: .gantt, open: open)
        folderAction(UI.folderToday, icon: UI.todayIcon, folder: id, destination: .today, open: open)
        folderAction(UI.folderReport, icon: UI.reportIcon, folder: id, destination: .report, open: open)
        folderAction(WorkWeekUI.title, icon: WorkWeekUI.symbol, folder: id, destination: .workWeek, open: open)
        folderAction(PeriodUI.customers, icon: PeriodUI.symbol, folder: id, destination: .period, open: open)
    }

    private func folderAction(_ title: String, icon: String, folder: String, destination: OmniFolderDestination,
                              open: @escaping (String, OmniFolderDestination, CustomerSources) -> Void) -> some View {
        Button {
            guard selection == .folder(folder), request == rendered, model.omniEnabled, !model.inProgress else { return }
            open(folder, destination, sources)
        } label: { Label(title, systemImage: icon) }
        .fixedSize()
    }

    private func folderStrip(_ page: Index.Page) -> some View {
        HStack(spacing: MistLayout.gap) {
            ForEach(page.scopes(selected: scope), id: \.self) { option in
                let count = page.counts[option, default: .zero]
                let active = scope == option
                Button { scope = option } label: {
                    VStack(spacing: MistLayout.compact) {
                        Text(count.formatted()).font(.title3.weight(.semibold)).monospacedDigit()
                        Text(option.label).font(.callout).lineLimit(1).minimumScaleFactor(PlannerLayout.periodScale)
                    }
                    .foregroundStyle(active ? Ink.accent : Ink.primary)
                    .padding(.vertical, MistLayout.gap).frame(maxWidth: .infinity)
                    .background(active ? Ink.selected : Ink.sidebar, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(option.label).accessibilityValue(count.formatted())
                .accessibilityAddTraits(active ? .isSelected : [])
                .help(option == .pending ? UI.pendingHelp : option == .overdue ? UI.overdueHelp : option.label)
            }
        }
    }

    private enum ProjectPeriodUI {
        static let allowHistory = false
    }

    private func periodTarget(_ page: Index.Page) -> (id: String, title: String)? {
        guard rendered == request, scope != .cancelled,
              let id = projectID, page.projectIDs == [id],
              listing?.current?.id == .project(id),
              let title = listing?.current?.path, !title.isEmpty
        else { return nil }
        return (id, title)
    }

    private func scopeStrip(_ page: Index.Page) -> some View {
        let period = periodTarget(page)
        let showHeading: Bool
        if let id = projectID, let access = headingAccess {
            showHeading = access.directory.permitsProject(id, omniEnabled: access.external)
        } else {
            showHeading = false
        }
        return HStack(spacing: MistLayout.gap) {
            ForEach(page.scopes(selected: scope), id: \.self) { option in
                Button { scope = option } label: {
                    HStack(spacing: MistLayout.gap) {
                        Text(option.label)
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
            if period != nil || showHeading { Divider() }
            if let period {
                ProjectPeriodButton(store: store, projectID: period.id, title: period.title,
                                    items: page.projectItems, version: request.version,
                                    allowHistory: ProjectPeriodUI.allowHistory)
                    .disabled(inline != nil || model.inProgress)
            }
            if let id = projectID, let access = headingAccess, showHeading {
                Button {
                    guard rendered == request, projectID == id else { return }
                    access.manage(id)
                } label: {
                    Label(ProjectHeadingUI.title, systemImage: ProjectHeadingUI.symbol)
                }
                .disabled(!access.enabled || rendered != request)
                .help(ProjectHeadingUI.help)
            }
        }.fixedSize()
    }

    private func briefingScope(_ key: Index.Key, page: Index.Page) -> OmniCustomerScope? {
        switch key {
        case .inbox: return nil
        case .folder(let id): return OmniCustomerScope(folderID: id, sources: page.sources)
        case .project(let id):
            guard let folder = page.projectFolderID ?? store.catalog?.projects.first(where: { $0.id == id })?.folderID
            else { return nil }
            return OmniCustomerScope(folderID: folder, projectID: id, sources: page.sources)
        }
    }

    private var projectID: String? {
        if case let .project(id) = selection { return id }
        return nil
    }

    private func progress(total: Int, finished: Int) -> some View {
        let fraction = total > .zero ? Double(finished) / Double(total) : nil
        return VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack {
                Text(total > .zero ? UI.fraction(finished, total) : UI.progress)
                Spacer()
                Text(fraction?.formatted(.percent.precision(.fractionLength(.zero))) ?? UI.noProgress)
            }.font(.caption.monospacedDigit()).foregroundStyle(Ink.secondary)
            ProgressView(value: fraction ?? .zero).tint(Ink.completion).progressViewStyle(.linear)
        }
        .frame(width: UI.bar).help(UI.calculation).accessibilityLabel(UI.progress)
    }

    @ViewBuilder private func taskRows(_ page: Index.Page) -> some View {
        if case .project(let id) = rendered?.selected, let headings = store.preferences.projectHeadings,
           !headings.headings(in: id).isEmpty, rendered?.version == store.generation {
            let target = rendered == request ? (inline?.entry.anchor ?? reveal ?? createdID) : nil
            ProjectHeadingRows(page.rows, project: id, headings: headings, hierarchy: page.hierarchy,
                               item: \.item, reveal: target, locked: inline != nil) { row in
                taskEntry(row, grouped: true)
            }
        } else if rendered?.scope == .all {
            // The full outline already applied its own depth and folding.
            ForEach(page.rows) { row in taskEntry(row).id(row.id) }
        } else {
            // Wait for the matching snapshot before revealing a newly added
            // child, otherwise the old outline does not know its ancestors.
            let target = rendered == request ? (inline?.entry.anchor ?? reveal ?? createdID) : nil
            PlannerTaskRows(page.rows, hierarchy: page.hierarchy, item: \.item,
                            reveal: target, locked: inline != nil) { row in
                taskEntry(row)
            }
        }
    }

    private func taskEntry(_ row: Index.Row, grouped: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: .zero) {
            taskRow(row, grouped: grouped).disabled(inline != nil)
            if let inline, inline.entry.anchor == row.id {
                InlineTaskRow(inline, depth: grouped ? .zero : row.depth, step: UI.taskIndent)
                    .padding(.leading, UI.entryGutter)
            }
        }
    }

    private func taskRow(_ row: Index.Row, grouped: Bool) -> some View {
        let item = row.item
        let title = item.title
        let timing = timestamp(row)
        let mark = PlanCalendarMark(item: item, today: listing?.day ?? .now,
                                    completion: toggleTask == nil ? .disabled : completion)
        return HStack(spacing: MistLayout.verticalInset) {
            if !grouped, rendered?.scope == .all {
                if row.hasChildren {
                    disclosure(collapsed.contains(row.id), name: title) { toggle(row.id, in: $collapsed) }
                } else { Color.clear.frame(width: UI.icon) }
            }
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
                        projectLabel(row)
                        if !grouped { ProjectHeadingCaption(item: item) }
                    }
                    Spacer()
                    Text(verbatim: timing).font(.callout).foregroundStyle(row.todayGroup == .overdue ? PlanCalendarLayout.amber : Ink.secondary)
                        .multilineTextAlignment(.trailing).fixedSize()
                }
                .padding(.vertical, MistLayout.interval)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help(title).accessibilityLabel(title + PlanPolicy.separator + item.status.label)
                .accessibilityValue(sources == .all ? item.origin.label + PlanPolicy.separator + timing : timing)
            if item.origin == .local || (row.canAddChild && mark.marker != .past) {
                PlanChildButton(item: item)
            }
            Menu { taskActions(row, mark: mark) } label: { Image(systemName: UI.menu) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(UI.actions).accessibilityLabel(title + PlanPolicy.separator + UI.actions)
        }
        .contextMenu { taskActions(row, mark: mark) }
        .padding(.leading, grouped ? .zero : CGFloat(min(UI.maxSteps, row.depth)) * UI.taskIndent)
        .background(highlighted == row.id ? Ink.selected : Color.clear,
                    in: RoundedRectangle(cornerRadius: ControlLayout.radius))
        .accessibilityAddTraits(highlighted == row.id ? .isSelected : [])
    }

    @ViewBuilder private func projectLabel(_ row: Index.Row) -> some View {
        if projectID != nil && sources == .all {
            Text(verbatim: row.item.origin.label).font(.caption).foregroundStyle(Ink.accent)
        } else if projectID == nil, let path = row.projectPath {
            HStack(spacing: MistLayout.gap) {
                if sources == .all {
                    Text(verbatim: row.item.origin.label).fixedSize().foregroundStyle(Ink.accent)
                }
                Text(verbatim: path).lineLimit(1).truncationMode(.middle)
            }
            .foregroundStyle(Ink.secondary).font(.caption)
        }
    }

    @ViewBuilder private func taskActions(_ row: Index.Row, mark: PlanCalendarMark) -> some View {
        if mark.marker != .past { ProjectHeadingMenu(item: row.item) }
        if let toggleTask, mark.canToggle {
            Button(mark.toggleLabel) { toggleTask(row.item) }
        }
        Button(UI.local) { edit(row.item) }
        if row.item.origin == .local { PlanInsertionButtons(item: row.item) }
        if row.item.origin == .omniFocus {
            Divider()
            if mark.marker == .past {
                Text(OmniCompletionAccess.history.message)
            } else if store.catalog?.supportsWriting == true && !model.omniRefresh.requiresRefresh {
                if let id = row.item.remoteID, store.catalog?.displayOnly?.contains(id) == true {
                    Text(UI.protected).help(OmniWritePolicy.protectedTitle.message)
                }
                Button(UI.sync) { write(.edit(row.item)) }.disabled(!row.editable)
                Button(UI.child) { write(.child(row.item)) }.disabled(!row.canAddChild)
                Button(PlanInsertion.sibling.title) { write(.sibling(row.item)) }.disabled(!row.editable)
            } else {
                Button(UI.refresh, action: read).help(OmniWritePolicy.refresh.message)
            }
        }
    }

    private func timestamp(_ row: Index.Row) -> String {
        let item = row.item
        if item.status == .cancelled { return item.status.label }
        if item.status == .done { return item.completed.map { $0.formatted(Desktop.dateFormat) + UI.end } ?? item.status.label }
        if let group = row.todayGroup, group == .overdue || group == .dueToday, let due = item.due {
            let format = PlanDeadline.isDateOnly(item) ? Desktop.dateFormat : OmniTodayUI.dateTime
            let deadline = group.label + OmniTodayUI.separator + due.formatted(format)
            return [deadline, row.schedule?.label].compactMap { $0 }.joined(separator: UI.lineBreak)
        }
        let due = item.due.map { $0.formatted(Desktop.dateFormat) + UI.due }
        guard let schedule = row.schedule else { return due ?? UI.unscheduled }
        if schedule.inherited {
            return [due, schedule.label].compactMap { $0 }.joined(separator: UI.lineBreak)
        }
        return schedule.label + UI.planned
    }

    private func load(_ request: Request, catalog: OmniCatalog) async {
        let cached = rendered?.version == request.version && rendered?.zone == request.zone &&
            rendered?.sources == request.sources ? listing?.index : nil
        let items = store.items, workScope = store.preferences.workScope
        // Each section owns its disclosures. Do not fold the source tree
        // first, as that could hide a child assigned to a different section.
        let grouped: Bool
        if case .project(let id) = request.selected {
            grouped = store.preferences.projectHeadings?.headings(in: id).isEmpty == false
        } else { grouped = false }
        let previous = rendered?.customer
        let summary = listing?.workbench
        let job = Task.detached(priority: .userInitiated) {
            if !request.query.isEmpty { try await Task.sleep(nanoseconds: Desktop.queryDelay) }
            let index = try cached ?? Index(catalog: catalog, items: items, sources: request.sources, workScope: workScope)
            let visible = try index.visibleNodes(collapsed: request.folded, query: request.query,
                                                 sourceFolderID: request.sourceFolderID)
            let current = request.selected.flatMap { id in index.nodes.first { $0.id == id } }
            let now = Date.now
            // Preserve a removed selection. Passing current?.id directly
            // would broaden a stale customer filter to all projects.
            let moved = request.projectFolderID.map { folder in
                guard case .project(let id) = request.selected else { return true }
                return !index.contains(projectID: id, in: folder)
            } ?? false
            let available = !moved && (request.selected == nil || current != nil)
            var page: Index.Page?
            var board: CustomerWorkbench?
            if let key = request.customer, available {
                if let summary, key.canReuse(previous, nextRefresh: summary.nextRefresh, now: now) {
                    board = summary
                } else {
                    let full = try CustomerWorkbench.load(index: index, folderID: key.folderID, now: now)
                    board = full.board
                    if request.scope == .all && request.collapsed.isEmpty { page = full.page }
                }
            }
            if available && page == nil {
                page = try index.page(selection: request.selected, scope: request.scope, collapsed: grouped ? [] : request.collapsed,
                                      now: now, projectFolderID: request.projectFolderID)
            }
            return Listing(index: index, visible: visible, current: current, page: page, workbench: board,
                           day: PlanPolicy.calendar.startOfDay(for: now))
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled, self.request == request else { return }
            listing = result
            rendered = request
            issue = nil
            guard let page = result.page else {
                showingProgress = false
                Desktop.log.info("Project selection no longer available")
                return
            }
            if page.progress != nil {
                Desktop.log.debug("Folder overview loaded, mixed=\(page.sources == .all), projects=\(page.projectIDs.count), rows=\(page.rows.count)")
            }
            let refresh = result.workbench?.nextRefresh ?? page.nextRefresh
            try await Task.sleep(for: .seconds(max(OmniTodayUI.minRefresh, refresh.timeIntervalSinceNow)))
            if !Task.isCancelled, self.request == request { clock = UUID() }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled, self.request == request else { return }
            Desktop.log.warning("Rejected project outline or search request")
            issue = (request, error.localizedDescription)
        }
    }
}
