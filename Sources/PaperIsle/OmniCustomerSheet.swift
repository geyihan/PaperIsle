import SwiftUI
import IsleCore

enum CustomerUI {
    static let title = "按文件夹", icon = "folder.badge.gearshape"
    static let choose = "选择 OmniFocus 文件夹"
    static let views = "常用筛选", save = "保存筛选", remove = "删除常用筛选"
    static let removeHelp = "只删除本机保存的筛选条件，不会修改任务或文件夹。"
    static let placeholder = "名称，如「本周交付」", saved = "已保存在本机"
    static let noViews = "选好文件夹后，可把常用的项目和标签组合保存在这里。"
    static let help = "包含子文件夹。选择项目或标签可进一步缩小范围。"
    static let notice = "应用后替换日历和今日任务的筛选条件，保留日历日期。"
    static let empty = "当前目录没有文件夹。可关闭面板，刷新 OmniFocus 后再试。"
    static let scopedEmpty = "工作范围内没有可选的文件夹。"
    static let outOfScope = "所选条件已失效或不在工作范围内，请重新选择。"
    static let orphan = "所选条件已失效", chooseAgain = "重新选择文件夹"
    static let reset = "清除文件夹筛选", apply = "应用筛选"
    static let workspace = CustomerWorkbenchPane.overview.rawValue
    static let fullFolder = "查看整个客户文件夹的项目、待办、交付成果和关联文档"
    static let todayHint = "含子文件夹 · 截止优先 · 按任务去重"
    static let pickProject = PlanCreationUI.chooseWithin
    static let localSaved = "已保存到本机。切换到「全部来源」可查看符合筛选的本机任务。"
    static let active = "文件夹筛选", loading = "正在核对文件夹…"
    static let folder = "文件夹", all = "全部项目", tags = "全部标签"
    static let sources = "任务来源", mixed = "含纸屿本地和 Markdown 待办，仅限目录内的项目。"
    static let sourceHelp = "按项目标识匹配。切换来源只影响显示与统计，不会上传本机任务。"
    static let width: CGFloat = 712, height: CGFloat = 430, sidebar: CGFloat = 214
    static let lines = 2
    static func count(_ value: Int) -> String { "含子文件夹，共 \(value) 个项目" }
}

struct CustomerPicker: View {
    let name: String
    let empty: String
    let choices: [PlanFacet]
    let labels: [String: String]
    @Binding var selection: String?
    @UIState private var presenting = false

    var body: some View {
        let title = selection.map { labels[$0] ?? CustomerUI.orphan } ?? empty
        Button { presenting = true } label: {
            HStack(spacing: MistLayout.gap) {
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: .zero)
                Image(systemName: "chevron.up.chevron.down").foregroundStyle(Ink.secondary)
            }
            .padding(.horizontal, MistLayout.interval).frame(height: PlannerLayout.stripHeight)
            .background(Ink.wash, in: RoundedRectangle(cornerRadius: ControlLayout.radius))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel(name).accessibilityValue(title).help(title)
        .popover(isPresented: $presenting) {
            OmniFacetPopover(options: choices, selected: Binding(get: { selection.map { [$0] } ?? [] },
                set: { if $0.count <= TaskFacetSelection.projectLimit { selection = $0.first } }),
                single: true, limit: TaskFacetSelection.projectLimit, close: { presenting = false },
                filters: .init(all: empty, unassigned: nil, onlyUnassigned: false, selectUnassigned: {}),
                labels: labels)
        }
    }
}

/// One editor for calendar and today. Editing the draft cannot change the
/// active report. Saved views use the existing atomic local plan archive.
struct OmniCustomerSheet: View {
    private typealias UI = CustomerUI
    @ObservedObject var store: PlanStore
    let apply: (OmniCustomerScope) -> Void
    @Environment(\.dismiss) private var dismiss
    @UIState private var draft: OmniCustomerScope?
    @UIState private var directory: OmniFolderIndex?
    @UIState private var version: UUID?
    private struct Request: Equatable, Sendable {
        let version: UUID
        let folder: String?
    }
    private struct Branch: Sendable {
        let request: Request
        let ids: Set<String>?
        let projects: [PlanFacet]
        let labels: [String: String]
    }
    @UIState private var branch: Branch?
    @UIState private var name = ""
    @UIState private var issue: String?
    @UIState private var saved = false
    @UIState private var removing: OmniSavedCustomer?

    init(store: PlanStore, current: OmniCustomerScope?, apply: @escaping (OmniCustomerScope) -> Void) {
        self.store = store
        self.apply = apply
        _draft = State(initialValue: current)
    }

    private var views: [OmniSavedCustomer] { store.preferences.savedCustomers ?? [] }
    private var request: Request { Request(version: store.generation, folder: draft?.folderID) }
    private var current: Branch? { branch?.request == request ? branch : nil }
    private var valid: Bool {
        guard let draft, let ids = current?.ids else { return false }
        if let project = draft.projectID, !ids.contains(project) { return false }
        if let tag = draft.tagID, directory?.tagLabel(tag) == nil { return false }
        return true
    }

    var body: some View {
        VStack(spacing: .zero) {
            HStack {
                Label(UI.title, systemImage: UI.icon).font(.title3.weight(.semibold))
                Spacer()
                Text(UI.help).foregroundStyle(Ink.secondary).font(.callout)
            }.padding(PlannerLayout.margin)
            Divider()
            HStack(spacing: .zero) {
                sidebar.frame(width: UI.sidebar).background(Ink.wash)
                Divider()
                Group {
                    if let directory, version == store.generation {
                        editor(directory)
                    } else if let issue {
                        Text(issue).foregroundStyle(.red)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack(spacing: MistLayout.interval) {
                if let issue {
                    Text(issue).foregroundStyle(.red).help(issue)
                } else {
                    Text(saved ? UI.saved : UI.notice).foregroundStyle(Ink.secondary)
                }
                Spacer()
                Button(PlannerLayout.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(UI.apply) {
                    perform { version in
                        guard valid, let draft, try store.catalog?.contains(draft) == true else {
                            throw OmniFolderIndex.unavailable
                        }
                        try store.checkRevision(version)
                        apply(draft)
                    }
                }.keyboardShortcut(.defaultAction).themedPrimary()
                    .disabled(!valid)
            }.font(.callout).padding(PlannerLayout.margin)
        }
        .frame(width: UI.width, height: UI.height).mistSheet().foregroundStyle(Ink.primary)
        .task(id: request) { await load(request) }
        .alert(UI.remove, isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { entry in
            Button(PlannerLayout.cancel, role: .cancel) {}
            Button(UI.remove, role: .destructive) {
                perform { try store.removeCustomer(entry.id, version: $0) }
            }
        } message: { _ in Text(UI.removeHelp) }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: MistLayout.interval) {
            Text(UI.views).font(.headline)
            if views.isEmpty {
                Text(UI.noViews).font(.callout).foregroundStyle(Ink.secondary)
            }
            ScrollView {
                LazyVStack(spacing: MistLayout.compact) {
                    ForEach(views) { view in
                        HStack {
                            Button {
                                draft = view.scope
                                name = ""
                                saved = false
                                issue = nil
                            } label: {
                                VStack(alignment: .leading, spacing: .zero) {
                                    Text(verbatim: view.name).lineLimit(1)
                                    if view.scope.sources == .all {
                                        Text(view.scope.sources.label).font(.caption).foregroundStyle(Ink.secondary)
                                    }
                                }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).help(view.name)
                            IconButton("trash", UI.remove) { removing = view }
                        }
                        .padding(.horizontal, MistLayout.gap).frame(height: PlannerLayout.stripHeight)
                        .background(draft == view.scope ? Ink.selected : Color.clear,
                                    in: RoundedRectangle(cornerRadius: ControlLayout.radius))
                    }
                }
            }
        }.padding(PlannerLayout.gap)
    }

    private func editor(_ index: OmniFolderIndex) -> some View {
        let ids = current?.ids
        return VStack(alignment: .leading, spacing: MistLayout.interval) {
            Grid(alignment: .leading, horizontalSpacing: PlannerLayout.gap, verticalSpacing: MistLayout.interval) {
                GridRow {
                    Text(UI.folder)
                    CustomerPicker(name: UI.folder, empty: UI.choose, choices: index.folders,
                                   labels: index.folderNames,
                                   selection: Binding(get: { draft?.folderID }, set: { id in
                                       if id != draft?.folderID { draft = id.map { OmniCustomerScope(folderID: $0) } }
                                   }))
                }
                GridRow {
                    Text(PlanGroup.project.label)
                    CustomerPicker(name: PlanGroup.project.label, empty: UI.all, choices: current?.projects ?? [],
                                   labels: current?.labels ?? [:],
                                   selection: Binding(get: { draft?.projectID }, set: { draft?.projectID = $0 }))
                        .disabled(ids == nil)
                }
                GridRow {
                    Text(PlanGroup.tag.label)
                    CustomerPicker(name: PlanGroup.tag.label, empty: UI.tags, choices: index.tags,
                                   labels: index.tagNames,
                                   selection: Binding(get: { draft?.tagID }, set: { draft?.tagID = $0 }))
                        .disabled(ids == nil)
                }
                GridRow {
                    Text(UI.sources)
                    Picker(UI.sources, selection: Binding(get: { draft?.sources ?? .omni },
                                                         set: { draft?.sources = $0 })) {
                        ForEach(CustomerSources.allCases) { value in Text(value.label).tag(value) }
                    }
                    .labelsHidden().pickerStyle(.segmented).disabled(ids == nil).help(UI.sourceHelp)
                }
            }
            Group {
                if current == nil { Text(UI.loading) }
                else if draft != nil && !valid {
                    Text(store.preferences.workScope.active ? UI.outOfScope : OmniFolderIndex.unavailable.message)
                        .foregroundStyle(.red)
                }
                else if index.folders.isEmpty { Text(store.preferences.workScope.active ? UI.scopedEmpty : UI.empty) }
                else if let ids {
                    Text(UI.count(ids.count) + (draft?.sources == .all ? PlanReport.Format.separator + UI.mixed : ""))
                }
                else { Text(UI.choose) }
            }.font(.callout).foregroundStyle(Ink.secondary).lineLimit(UI.lines)
            Divider()
            HStack {
                TextField(UI.placeholder, text: $name).textFieldStyle(.roundedBorder)
                    .accessibilityLabel(OmniSavedCustomer.nameField)
                Button(UI.save) {
                    guard valid, let draft else { return }
                    perform {
                        try store.saveCustomer(name: name, scope: draft, version: $0)
                        name = ""
                        saved = true
                    }
                }.disabled(!valid || name.clean.isEmpty)
            }
        }
        .padding(PlannerLayout.margin)
        .onChange(of: draft) { _, _ in issue = nil; saved = false }
    }

    private func perform(_ action: (UUID) throws -> Void) {
        do {
            issue = nil
            saved = false
            guard let version, version == store.generation else { throw PlanArchivePolicy.stale }
            try action(version)
        } catch { issue = error.localizedDescription }
    }

    private func load(_ input: Request) async {
        guard let catalog = store.catalog else { issue = OmniFolderIndex.unavailable.message; return }
        let workScope = store.preferences.workScope
        let previous = version == input.version ? directory : nil
        let task = Task.detached(priority: .userInitiated) {
            let index = try previous ?? OmniFolderIndex(catalog: catalog, work: workScope.resolve(catalog: catalog))
            let ids = try input.folder.flatMap { try index.projectIDs(in: $0) }
            let projects = ids.map { selected in index.projects.filter { selected.contains($0.id) } } ?? []
            let labels = ids.map { selected in index.projectNames.filter { selected.contains($0.key) } } ?? [:]
            return (index, Branch(request: input, ids: ids, projects: projects, labels: labels))
        }
        do {
            let (index, result) = try await withTaskCancellationHandler(operation: { try await task.value },
                                                                       onCancel: { task.cancel() })
            guard !Task.isCancelled, input == request else { return }
            directory = index
            branch = result
            version = input.version
        } catch is CancellationError {} catch {
            if !Task.isCancelled, input == request { issue = error.localizedDescription }
        }
    }
}

struct CustomerScopeBar: View {
    private typealias UI = CustomerUI
    @ObservedObject var store: PlanStore
    let scope: OmniCustomerScope
    let showConditions: Bool
    let choose: () -> Void
    let clear: () -> Void
    let open: () -> Void
    let switchSources: (CustomerSources) -> Void
    private struct Request: Equatable {
        let version: UUID
        let scope: OmniCustomerScope
    }
    @UIState private var rendered: Request?
    @UIState private var label: String?

    var body: some View {
        let input = Request(version: store.generation,
                            scope: showConditions ? scope : OmniCustomerScope(folderID: scope.folderID))
        let current = rendered == input
        let title = current ? label ?? UI.orphan : UI.loading
        HStack(spacing: MistLayout.interval) {
            Button(action: choose) {
                Label { Text(verbatim: title).lineLimit(1).truncationMode(.middle) } icon: {
                    Image(systemName: CustomerUI.icon)
                }
            }
            .buttonStyle(.plain).foregroundStyle(Ink.accent).help(title)
            IconButton("xmark.circle.fill", UI.reset, action: clear)
            Spacer(minLength: .zero)
            Picker(UI.sources, selection: Binding(get: { scope.sources }, set: { switchSources($0) })) {
                ForEach(CustomerSources.allCases) { value in Text(value.label).tag(value) }
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize().help(UI.sourceHelp)
            .disabled(!current || label == nil)
            Button(UI.chooseAgain, action: choose).fixedSize()
            Button(UI.workspace, action: open).fixedSize().help(UI.fullFolder)
                .disabled(!current || label == nil)
        }
        .font(.callout)
        .padding(.horizontal, PlannerLayout.margin)
        .frame(height: PlannerLayout.footer).background(Ink.wash)
        .task(id: input) {
            let catalog = store.catalog
            let workScope = store.preferences.workScope
            let worker = Task.detached(priority: .userInitiated) { () throws -> String? in
                guard let catalog else { return nil }
                let work = try workScope.resolve(catalog: catalog)
                return try OmniFolderIndex(catalog: catalog, work: work).resolve(input.scope)?.label
            }
            let result = try? await withTaskCancellationHandler(operation: { try await worker.value },
                                                                 onCancel: { worker.cancel() })
            guard !Task.isCancelled, input.version == store.generation else { return }
            label = result
            rendered = input
        }
    }
}
