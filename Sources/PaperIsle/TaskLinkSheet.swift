import AppKit
import SwiftUI
import IsleCore

enum TaskPanelLayout {
    static let height: CGFloat = 504
    static let margin: CGFloat = 20
    static let sectionGap: CGFloat = 14
    static let tabsWidth: CGFloat = 300, previewHeight: CGFloat = 214
    static let headerIcon: CGFloat = 22
    static let fieldLabel: CGFloat = 60
    static let rowHeight: CGFloat = 27
    static let footerHeight: CGFloat = 64
    static let previewLines = 3
    static let dueDays = 1
    static var defaultDue: Date {
        let tomorrow = Calendar.current.date(byAdding: .day, value: dueDays, to: .now) ?? .now
        return Calendar.current.dateInterval(of: .minute, for: tomorrow)?.start ?? tomorrow
    }
    static let date = Date.FormatStyle.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN"))
    static let privacy = "需 OmniFocus 4 Pro。发送的内容可能随 OmniFocus 同步。"
    static let byName = "手动填写", byID = "从目录选择"
    static let noCatalog = "启用扩展后，在计划中心读取 OmniFocus 即可选择项目和标签。也可按唯一名称填写。"
    static let manualHint = "仅使用当前填写的名称。重名项目或标签请从目录选择。"
    static let project = "项目", tags = "标签"
    static let projectHint = "留空放入收件箱，或填写已有项目的完整名称"
    static let tagsHint = "已有标签名，多个用逗号分隔"
    static let snapshot = "显示上次核对的状态。刷新只查询本文关联的任务。"
    static let existing = "关联已有"
    static let localOnly = "仅在本机建立关联，不会向 OmniFocus 发送文档或选中文字。"
    static let linked = "已关联本文，OmniFocus 任务保持原样。"
    static let reload = "重新载入", reloadIcon = "externaldrive"
    static let reloadHelp = "重新读取本机计划和关联记录，不访问 OmniFocus"
    static let emptyLinks = "可新建任务，或在“关联已有”中选择已同步的任务。"
    static let discard = "放弃未提交的输入？", confirmDiscard = "放弃并关闭", keepEditing = "继续编辑"
    static let removeHint = "OmniFocus 任务会保留。若任务中已有回链，移除后仍可打开文档，但无法再定位选区。"
    static let removePendingHint = TaskLinkPolicy.confirmUnknown + "若任务来自纪要，移除后仍需单独核对行动项占位。"
    static let removePending = "已核对未找到任务，移除待核对记录"
    static let removeLink = "移除关联"
    static let showPlan = "在计划中心查看任务", planIcon = "calendar"
    static let finishInput = "请先处理未提交的输入，再离开此面板。"
}

struct TaskLinkSheet: View {
    typealias Layout = TaskPanelLayout
    private enum Tab { case create, existing, links }
    private struct Choices {
        let version: UUID
        let projects: [PlanFacet]
        let tags: [PlanFacet]
    }
    private let model: Workspace
    private let entry: Entry
    @ObservedObject private var store: TaskLinkStore
    @ObservedObject private var plans: PlanStore
    @ObservedObject private var transfer: TaskTransfer
    @Environment(\.dismiss) private var dismiss
    @UIState private var tab: Tab
    @UIState private var draft: TaskDraft
    @UIState private var startingTitle: String
    @UIState private var discard = false
    @UIState private var dueDate = Layout.defaultDue
    @UIState private var problem: String?
    @UIState private var feedback: String?
    @UIState private var removing: TaskLink?
    @UIState private var recovering: TaskLink?
    @UIState private var pasted = ""
    @UIState private var preview = false
    @UIState private var choices: Choices?
    @UIState private var preparing = true
    @UIState private var byName = false
    @UIState private var selection = TaskFacetSelection()
    @UIState private var attached: PlanItem?

    init(model: Workspace, entry: Entry, anchor: Clipping?) {
        self.model = model
        self.entry = entry
        self.store = model.taskLinks
        self.plans = model.plans
        self.transfer = model.taskTransfer
        let existing = model.taskLinks.items.contains { $0.key == entry.id }
        _tab = State(initialValue: anchor == nil && existing ? .links : .create)
        let draft = TaskDraft(entry: entry, anchor: anchor)
        _draft = State(initialValue: draft)
        _startingTitle = State(initialValue: draft.title)
    }

    private var hasInput: Bool {
        draft.title != startingTitle || !draft.project.isEmpty || !draft.tagText.isEmpty ||
            !draft.includeQuote || draft.due != nil || selection != TaskFacetSelection() ||
            (recovering != nil && !pasted.isEmpty)
    }

    private var hint: String {
        switch tab {
        case .create: Layout.privacy
        case .existing: Layout.localOnly
        case .links: Layout.snapshot
        }
    }

    var body: some View {
        VStack(spacing: .zero) {
            header
            Divider()
            Group {
                if let issue = store.issue {
                    VStack(spacing: MistLayout.interval) {
                        BlankState(symbol: "externaldrive.badge.exclamationmark", title: "无法读取关联记录", detail: issue)
                        Button(Layout.reload, action: reload)
                    }
                } else if tab == .create {
                    if preparing { ProgressView().controlSize(.small) }
                    else { ScrollView { form } }
                } else if tab == .existing {
                    ExistingTaskPicker(plans: plans, store: store, key: entry.id, anchor: draft.anchor,
                                       reload: reload, attach: attach)
                } else {
                    if let attached, attached.key == entry.id {
                        OmniActionControl(model: model, item: attached, linkOnly: true) { _ in
                            self.attached = nil
                            feedback = "回链已在 OmniFocus 中核对。"
                        }
                    }
                    associations
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Ink.paper)
            Divider()
            footer
        }
        .frame(width: Desktop.sheetWidth, height: Layout.height)
        .mistSheet()
        .foregroundStyle(Ink.primary)
        .interactiveDismissDisabled(transfer.busy || hasInput)
        .disabled(transfer.busy)
        .onChange(of: tab == .create || hasInput, initial: true) { _, editing in
            transfer.editing = editing
        }
        .task(id: plans.generation) { await loadChoices() }
        .onDisappear { transfer.editing = false }
        .confirmationDialog(Layout.discard, isPresented: $discard, titleVisibility: .visible) {
            Button(Layout.confirmDiscard, role: .destructive) { dismiss() }
            Button(Layout.keepEditing, role: .cancel) {}
        }
        .confirmationDialog("移除本机关联？", isPresented: Binding(get: { removing != nil },
                            set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { link in
            Button(link.remoteID == nil ? Layout.removePending : Layout.removeLink, role: .destructive) {
                perform {
                    try model.removeDocumentLink(link)
                    if recovering?.id == link.id { recovering = nil }
                    feedback = "已移除本机关联，OmniFocus 任务保持原样。"
                }
            }
            Button("取消", role: .cancel) {}
        } message: { link in
            Text(link.remoteID == nil ? Layout.removePendingHint : Layout.removeHint)
        }
    }

    private var header: some View {
        HStack(spacing: MistLayout.interval) {
            Image(systemName: "checkmark.circle").font(.system(size: Layout.headerIcon)).foregroundStyle(Ink.accent)
            VStack(alignment: .leading, spacing: MistLayout.compact) {
                Text("OmniFocus").font(.title3.weight(.semibold))
                Text(verbatim: entry.doc.title).lineLimit(1).font(.callout).foregroundStyle(Ink.secondary)
            }
            Spacer()
            Picker("任务视图", selection: Binding(get: { tab }, set: {
                clear()
                tab = $0
            })) {
                Text("新建任务").tag(Tab.create)
                Text(Layout.existing).tag(Tab.existing)
                Text("已关联 \(store.items.lazy.filter { $0.key == entry.id }.count)").tag(Tab.links)
            }.navigationSegments().frame(width: Layout.tabsWidth)
        }.padding(.horizontal, Layout.margin).padding(.vertical, Layout.sectionGap)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: Layout.sectionGap) {
            field("任务名称") { TextField("填写任务名称", text: $draft.title) }
            field(Layout.project) {
                if let choices, !byName {
                    OmniFacetPicker(options: choices.projects, selected: $selection.projectIDs,
                                    kind: .project, limit: TaskFacetSelection.projectLimit)
                } else {
                    TextField(Layout.projectHint, text: $draft.project)
                }
                if choices != nil {
                    Button(byName ? Layout.byID : Layout.byName) { clear(); byName.toggle() }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                }
            }
            field(Layout.tags) {
                if let choices, !byName {
                    OmniFacetPicker(options: choices.tags, selected: $selection.tagIDs,
                                    kind: .tag, limit: TaskLinkPolicy.maxTags)
                } else {
                    TextField(Layout.tagsHint, text: $draft.tagText)
                }
            }
            if byName || choices == nil {
                Text(choices == nil ? Layout.noCatalog : Layout.manualHint)
                    .font(.callout).foregroundStyle(Ink.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            field("截止时间") {
                Toggle("设置截止时间", isOn: Binding(get: { draft.due != nil }, set: { draft.due = $0 ? dueDate : nil }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
                if draft.due != nil {
                    DatePicker("截止时间", selection: $dueDate, in: TaskLinkPolicy.firstDue...TaskLinkPolicy.lastDue,
                               displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden().onChange(of: dueDate) { _, date in draft.due = date }
                } else { Text("不设置").foregroundStyle(Ink.secondary) }
                Spacer()
            }
            Divider()
            HStack {
                Text("任务备注").fontWeight(.medium)
                if draft.anchor != nil { Toggle("附上选中文字", isOn: $draft.includeQuote) }
                Spacer()
                Button("预览完整备注") { preview = true }.buttonStyle(.link)
                    .popover(isPresented: $preview) {
                        ScrollView {
                            Text(verbatim: draft.note).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(MistLayout.toolbarInset)
                        }.frame(width: ControlLayout.detailWidth, height: Layout.previewHeight)
                    }
            }
            VStack(alignment: .leading, spacing: MistLayout.gap) {
                if let anchor = draft.anchor, draft.includeQuote {
                    Text(verbatim: anchor.quote).lineLimit(Layout.previewLines).lineSpacing(MistLayout.compact)
                }
                HStack(spacing: MistLayout.gap) {
                    Image(systemName: "link")
                    Text(verbatim: draft.source).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(draft.anchor == nil ? "文档回链" : "原文回链").fixedSize()
                }.font(.callout).foregroundStyle(Ink.secondary)
            }
            .padding(MistLayout.interval)
            .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            if draft.anchor != nil {
                Text("纸屿会在本机保留选中文字，用于从任务返回原文。")
                    .font(.callout).foregroundStyle(Ink.secondary)
            }
            Spacer(minLength: .zero)
        }
        .padding(Layout.margin)
    }

    private func field<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: MistLayout.interval) {
            Text(label).foregroundStyle(Ink.secondary).frame(width: Layout.fieldLabel, alignment: .leading)
            content()
        }.frame(minHeight: Layout.rowHeight).textFieldStyle(.roundedBorder)
    }

    private var associations: some View {
        let links = model.displayTaskLinks(for: entry.id)
        let available = Set(plans.items.lazy.filter { $0.origin == .omniFocus && $0.key == entry.id }.compactMap(\.remoteID))
        return VStack(spacing: .zero) {
            HStack(spacing: MistLayout.interval) {
                Text("本文任务").font(.headline)
                Spacer()
                Button(action: reload) {
                    Label(Layout.reload, systemImage: Layout.reloadIcon)
                }.help(Layout.reloadHelp)
                Button { refresh() } label: {
                    Label("刷新状态", systemImage: "arrow.clockwise")
                }.disabled(!links.contains { $0.remoteID != nil })
            }.padding(.horizontal, Layout.margin).padding(.vertical, Layout.sectionGap)
            Divider()
            if links.isEmpty {
                BlankState(symbol: "checkmark.circle", title: "本文还没有关联任务",
                           detail: Layout.emptyLinks)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: .zero) {
                        ForEach(links) { link in
                            row(link, inPlan: link.remoteID.map(available.contains) == true && plans.issue == nil)
                            Divider()
                        }
                    }.padding(.horizontal, Layout.margin)
                }
            }
        }
    }

    private func row(_ link: TaskLink, inPlan: Bool) -> some View {
        VStack(alignment: .leading, spacing: MistLayout.gap) {
            HStack(spacing: MistLayout.interval) {
                Image(systemName: link.status?.symbol ?? "exclamationmark.circle")
                    .font(.title3).foregroundStyle(link.status == .completed ? Ink.completion : Ink.secondary)
                VStack(alignment: .leading, spacing: MistLayout.verticalInset) {
                    Text(verbatim: link.title).lineLimit(1).help(link.title)
                    HStack(spacing: MistLayout.gap) {
                        Text(link.status?.label ?? "待核对").fontWeight(.medium)
                        if let date = link.observedAt { Text(date.formatted(Layout.date)) }
                        if let anchor = link.anchor { Text(verbatim: anchor.quote).lineLimit(1) }
                    }.font(.callout).foregroundStyle(Ink.secondary)
                }
                Spacer(minLength: .zero)
                if let id = link.remoteID {
                    if inPlan {
                        IconButton(Layout.planIcon, Layout.showPlan) {
                            perform { try model.openLinkedTask(link) }
                        }.disabled(hasInput).help(hasInput ? Layout.finishInput : Layout.showPlan)
                    }
                    IconButton("arrow.up.right.square", "在 OmniFocus 打开") { openTask(id) }
                } else {
                    Button("核对链接") { clear(); recovering = link; pasted = "" }
                }
                IconButton("text.magnifyingglass", "返回来源文档") {
                    model.panel = nil
                    model.follow(.task(TaskBacklink(key: link.key, id: link.id)))
                }.disabled(hasInput).help(hasInput ? Layout.finishInput : "返回来源文档")
                IconButton("minus.circle", "移除本机关联") { removing = link }
            }
            if recovering?.id == link.id {
                HStack {
                    TextField("粘贴已核对的 OmniFocus 任务链接", text: $pasted).textFieldStyle(.roundedBorder)
                    Button("验证并关联") { recover(link) }.disabled(pasted.isEmpty)
                    Button("取消") { clear(); recovering = nil }
                }
            }
        }.padding(.vertical, Layout.sectionGap)
    }

    private var footer: some View {
        HStack(spacing: MistLayout.interval) {
            if transfer.busy {
                ProgressView().controlSize(.small)
                Text("正在等待 OmniFocus…").font(.callout)
            } else {
                Text(problem ?? feedback ?? hint)
                    .foregroundStyle(problem != nil ? Color.red : (feedback == nil ? Ink.secondary : Ink.accent))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: .zero)
            Button(tab == .create ? "取消" : "完成") {
                if hasInput { discard = true } else { dismiss() }
            }.keyboardShortcut(.cancelAction)
            if tab == .create && store.issue == nil {
                Button("创建到 OmniFocus") { submit() }.mistPrimaryAction()
                    .disabled(preparing || draft.title.clean.isEmpty)
            }
        }.padding(.horizontal, Layout.margin).frame(height: Layout.footerHeight)
    }

    private func clear() { problem = nil; feedback = nil }

    private func reload() {
        clear()
        plans.reload()
        if let issue = plans.issue { problem = issue }
        if store.issue == nil, let recovering, !store.items.contains(recovering) { self.recovering = nil }
    }

    private func attach(_ item: PlanItem, anchor: Clipping?, version: UUID) {
        perform {
            attached = try model.attachExistingTask(item, to: entry, anchor: anchor, version: version)
            tab = .links
            feedback = Layout.linked
        }
    }

    private func perform(_ operation: () throws -> Void) {
        clear()
        do { try operation() } catch { problem = error.localizedDescription }
    }

    private func openTask(_ id: String) {
        guard model.omniEnabled else { return }
        perform {
            let url = try TaskLinkPolicy.remoteURL(id)
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: OmniFocusScript.bundleID) else {
                throw Problem("未找到 Mac 版 OmniFocus 4。")
            }
            Task { @MainActor in
                guard model.omniEnabled else { return }
                do { _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) }
                catch { problem = "无法打开 OmniFocus 任务，请检查应用和关联状态。" }
            }
        }
    }

    private func loadChoices() async {
        preparing = true
        guard model.omniEnabled, model.plans.issue == nil,
              let catalog = model.plans.catalog, let tags = catalog.tags else {
            if selection == TaskFacetSelection() { choices = nil }
            preparing = false
            return
        }
        let version = model.plans.generation
        let worker = Task.detached(priority: .userInitiated) { try catalog.projectFacets() }
        do {
            let projects = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                 onCancel: { worker.cancel() })
            guard !Task.isCancelled, version == plans.generation else { return }
            if choices == nil, !draft.project.isEmpty || !draft.tagText.isEmpty { byName = true }
            choices = Choices(version: version, projects: projects, tags: tags)
        } catch is CancellationError { return } catch {
            problem = error.localizedDescription
        }
        preparing = false
    }

    private func resetDraft() {
        tab = .links
        draft = TaskDraft(entry: entry, anchor: nil)
        startingTitle = draft.title
        selection = TaskFacetSelection()
        byName = false
    }

    private func submit() {
        guard model.isTaskSourceCurrent(entry), !model.inProgress else {
            problem = "文档正在加载或已变化，请重新打开。"
            return
        }
        guard !preparing else { return }
        var request = draft
        if !byName, choices != nil {
            request.project = ""
            request.tagText = ""
            request.selectedIDs = selection
        }
        run { [request] in
            do {
                if let selected = request.selectedIDs {
                    guard let choices, let catalog = model.plans.catalog else { throw TaskFacetSelection.invalid }
                    try model.plans.checkRevision(choices.version)
                    try selected.validate(in: catalog)
                }
                try await transfer.submit(request)
                plans.reconcileTaskLinks()
                feedback = "已创建任务并关联本文。"
            } catch {
                if store.items.contains(where: { $0.id == request.route.id }) {
                    resetDraft()
                }
                throw error
            }
            resetDraft()
        }
    }

    private func refresh() {
        run {
            try await transfer.refresh(entry.id)
            feedback = "已核对本文的任务状态。"
        }
    }

    private func recover(_ link: TaskLink) {
        let input = pasted
        run {
            try await transfer.recover(link, pasted: input)
            plans.reconcileTaskLinks()
            recovering = nil
            feedback = "已验证任务并恢复关联。"
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !transfer.busy else { return }
        clear()
        Task { @MainActor in
            do { try await operation() } catch { problem = error.localizedDescription }
        }
    }
}
