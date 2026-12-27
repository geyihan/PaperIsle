import Foundation
import SwiftUI
import OSLog
import IsleCore

/// Identifiers are opaque. No URL can request an edit, supply text or grant access.
struct OmniCompanionRoute: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        case tasks([String])
        case project(String)
        case folder(String)
        case perspective(String)
        case dashboard(Dashboard)
    }

    enum Dashboard: String, Sendable {
        case today
        case status
        var label: String { self == .today ? "今日任务" : "同步状态" }
    }
    enum Purpose: String, Sendable {
        case view
        case taskNote = "task-note"
        case projectNote = "project-note"
        case focus = "focus-preview"
        case gantt
        case workbench
        var hint: String {
            switch self {
            case .view: "只读链接 · 使用上次同步的数据"
            case .taskNote, .projectNote: "核对后可新建关联笔记"
            case .focus: "核对后可进入专注，计时保持暂停"
            case .gantt: "核对后可定位甘特图"
            case .workbench: "核对后可进入项目工作台"
            }
        }
    }
    private(set) var purpose: Purpose = .view
    static let host = "omnifocus"
    static let endpoint = "task"
    private static let base = "\(Desktop.scheme)://\(host)/"
    static let prefix = base + endpoint + "/"
    static let selectionPrefix = base + "tasks/"
    static let projectPrefix = base + "project/"
    static let folderPrefix = base + "folder/"
    static let perspectivePrefix = base + "perspective/"
    static let separator: Character = ","
    static let maxSelection = 12
    static let maxBytes = selectionPrefix.utf8.count + maxSelection * (TaskLinkPolicy.maxID + 1) - 1
    let target: Target

    var taskID: String? {
        guard case .tasks(let ids) = target, ids.count == 1 else { return nil }
        return ids.first
    }

    private static func valid(_ id: String) -> Bool {
        TaskLinkPolicy.validID(id) && !TaskLinkPolicy.isOccurrenceID(id)
    }

    init?(taskID: String) { self.init(taskIDs: [taskID]) }

    init?(taskIDs: [String]) {
        guard !taskIDs.isEmpty, taskIDs.count <= Self.maxSelection, taskIDs.allSatisfy(Self.valid),
              Set(taskIDs).count == taskIDs.count else { return nil }
        target = .tasks(taskIDs)
    }

    init?(projectID: String) {
        guard Self.valid(projectID) else { return nil }
        target = .project(projectID)
    }

    init(dashboard: Dashboard) { target = .dashboard(dashboard) }

    init?(folderID: String) {
        guard Self.valid(folderID) else { return nil }
        target = .folder(folderID)
    }

    init?(perspectiveID: String) {
        guard Self.valid(perspectiveID) else { return nil }
        target = .perspective(perspectiveID)
    }

    init?(purpose: Purpose, id: String) {
        switch purpose {
        case .focus, .taskNote: self.init(taskID: id)
        case .gantt, .workbench, .projectNote: self.init(projectID: id)
        case .view: return nil
        }
        self.purpose = purpose
    }

    var address: String {
        let prefix = Self.base + purpose.rawValue + "/"
        switch target {
        case .tasks(let ids):
            if purpose != .view { return prefix + ids[0] }
            return (ids.count == 1 ? Self.prefix : Self.selectionPrefix) + ids.joined(separator: String(Self.separator))
        case .project(let id): return (purpose == .view ? Self.projectPrefix : prefix) + id
        case .folder(let id): return Self.folderPrefix + id
        case .perspective(let id): return Self.perspectivePrefix + id
        case .dashboard(let page): return Self.base + page.rawValue
        }
    }

    init?(_ url: URL) {
        guard url.baseURL == nil else { return nil }
        let raw = url.absoluteString
        guard raw.utf8.count <= Self.maxBytes else { return nil }
        if raw.hasPrefix(Self.base), let page = Dashboard(rawValue: String(raw.dropFirst(Self.base.count))) {
            self.init(dashboard: page)
        } else if raw.hasPrefix(Self.prefix) {
            self.init(taskID: String(raw.dropFirst(Self.prefix.count)))
        } else if raw.hasPrefix(Self.selectionPrefix) {
            let suffix = raw.dropFirst(Self.selectionPrefix.count)
            self.init(taskIDs: suffix.split(separator: Self.separator, maxSplits: Self.maxSelection,
                                            omittingEmptySubsequences: false).map(String.init))
        } else if raw.hasPrefix(Self.projectPrefix) {
            self.init(projectID: String(raw.dropFirst(Self.projectPrefix.count)))
        } else if raw.hasPrefix(Self.folderPrefix) {
            self.init(folderID: String(raw.dropFirst(Self.folderPrefix.count)))
        } else if raw.hasPrefix(Self.perspectivePrefix) {
            self.init(perspectiveID: String(raw.dropFirst(Self.perspectivePrefix.count)))
        } else if raw.hasPrefix(Self.base) {
            let parts = raw.dropFirst(Self.base.count).split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let purpose = Purpose(rawValue: String(parts[0])) else { return nil }
            self.init(purpose: purpose, id: String(parts[1]))
        } else { return nil }
        guard address.utf8.elementsEqual(raw.utf8) else { return nil }
    }
}

/// Only verified local identities provide display content.
struct OmniCompanionRequest: Equatable, Sendable {
    static let busy = "请先结束当前操作，再打开伴侣链接。"
    static let unavailable = "无法在当前工作范围内打开所选任务或项目。请核对扩展开关和本机同步状态。"
    let route: OmniCompanionRoute
    let version: UUID

    struct Preview: Equatable, Sendable {
        let task: UUID
        let occurrence: UUID
        let title: String
        let project: String?
        let status: PlanStatus
        let planned: Date?
        let due: Date?
        var projectID: String? = nil
    }

    struct Selection: Equatable, Sendable {
        let project: PlanFacet?
        let rows: [Preview]
        let context: String?
        let paths: [[String]]
        private let positions: [UUID: Int]

        init(project: PlanFacet?, rows: [Preview], context: String? = nil, paths: [[String]] = []) {
            self.paths = paths
            self.context = context
            self.project = project
            self.rows = rows
            var index = [UUID: Int]()
            for i in rows.indices { index[rows[i].task] = i }
            positions = index
        }

        func row(_ id: UUID?) -> Preview? {
            guard let id, let position = positions[id] else { return nil }
            return rows[position]
        }
    }

    /// Resolve all endpoints against the same graph. A selected task missing
    /// from this snapshot invalidates the whole request, never a partial result.
    func selection(enabled: Bool, version current: UUID, items: [PlanItem], catalog: OmniCatalog?,
                   preferences: PlanPreferences, expected: PlanItem? = nil, links: [TaskLink]? = nil) throws -> Selection {
        try Task.checkCancellation()
        if case .dashboard(let page) = route.target {
            guard enabled, version == current, expected == nil else { throw PlanArchivePolicy.stale }
            return Selection(project: nil, rows: [], context: page.label)
        }
        guard enabled, version == current, items.count <= PlanPolicy.maxItems, let catalog,
              catalog.taskIDs.count <= PlanPolicy.maxRemote, let completion = catalog.completionStates else {
            throw PlanArchivePolicy.stale
        }
        try preferences.validate()
        try catalog.validate(items: items)
        let scope = try preferences.workScope.resolve(catalog: catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        let dropped = Set(catalog.projects.lazy.filter { $0.status == .dropped }.map(\.id))
        // Names are not unique. Retain only the selected objects' ancestor
        // identities so a refresh cannot silently reopen a moved selection.
        func path(from first: String?, parent: (String) -> String?) throws -> [String] {
            var path = [String](), cursor = first
            while let id = cursor {
                guard path.count < PlanPolicy.maxDepth, !path.contains(id) else { throw PlanArchivePolicy.invalidSync }
                path.append(id)
                cursor = parent(id)
            }
            return path
        }
        let folders = catalog.folders.reduce(into: [String: String]()) { $0[$1.id] = $1.parentID }
        let projects = catalog.projects.reduce(into: [String: String]()) { $0[$1.id] = $1.folderID }
        let selected: Set<String>
        let project: PlanFacet?
        switch route.target {
        case .dashboard: throw PlanArchivePolicy.stale
        case .folder(let id):
            guard expected == nil, scope.allowsFolder(id),
                  let label = try OmniFolderIndex(catalog: catalog, work: scope).label(for: id) else {
                throw PlanArchivePolicy.stale
            }
            return Selection(project: nil, rows: [], context: label,
                             paths: [try path(from: folders[id]) { folders[$0] }])
        case .perspective(let id):
            guard expected == nil, catalog.capabilities?.supports(.perspectives) == true,
                  let row = catalog.perspectives?.first(where: { $0.id == id }) else { throw PlanArchivePolicy.stale }
            return Selection(project: nil, rows: [], context: row.name)
        case .tasks(let keys):
            selected = Set(keys)
            project = nil
        case .project(let key):
            guard expected == nil, scope.allowsProject(key),
                  let status = catalog.projects.first(where: { $0.id == key })?.status, status != .dropped,
                  let facet = try catalog.projectFacets().first(where: { $0.id == key }) else {
                throw PlanArchivePolicy.stale
            }
            project = facet
            selected = []
        }

        var primary = [String: TaskLink]()
        if let links {
            guard links.count <= TaskLinkArchivePolicy.maxItems else { throw TaskLinkArchivePolicy.stale }
            for link in links {
                guard let id = link.remoteID else { continue }
                guard primary.updateValue(link, forKey: id) == nil else { throw TaskLinkArchivePolicy.stale }
            }
        }
        var ids = Set<UUID>(), occurrences = Set<UUID>()
        var found = [String: Preview]()
        for row in items {
            try Task.checkCancellation()
            guard ids.insert(row.id).inserted, occurrences.insert(row.reviewIdentity).inserted else {
                throw PlanArchivePolicy.invalidSync
            }
            guard row.origin == .omniFocus, let key = row.remoteID else { continue }
            if let project {
                guard row.project?.id == project.id, !row.missing, row.status != .cancelled,
                      completion[key]?.past == false, ExistingTaskLink.isCurrent(key, catalog: catalog) else { continue }
            } else {
                guard selected.contains(key) else { continue }
                guard completion[key]?.past == false, ExistingTaskLink.isCurrent(key, catalog: catalog),
                      !row.missing, row.status != .cancelled else { throw PlanArchivePolicy.stale }
            }
            guard scope.includes(row), row.project.map({ !dropped.contains($0.id) }) ?? true,
                  found[key] == nil, expected == nil || expected == row else { throw PlanArchivePolicy.stale }
            if links != nil {
                guard row.key == primary[key]?.key, row.anchor == primary[key]?.anchor else {
                    throw TaskLinkArchivePolicy.stale
                }
            }
            try row.validate()
            found[key] = Preview(task: row.id, occurrence: row.reviewIdentity, title: row.title,
                                 project: row.project?.fullName, status: row.status, planned: row.planned, due: row.due, projectID: row.project?.id)
        }
        try Task.checkCancellation()
        switch route.target {
        case .tasks(let keys):
            let rows = try keys.map { id -> Preview in
                guard let row = found[id] else { throw PlanArchivePolicy.stale }
                return row
            }
            let identities = try zip(keys, rows).flatMap { id, row in
                [try path(from: catalog.parents[id]) { catalog.parents[$0] },
                 try path(from: row.projectID.flatMap { projects[$0] }) { folders[$0] }]
            }
            return Selection(project: nil, rows: rows, paths: identities)
        case .folder, .perspective, .dashboard: throw PlanArchivePolicy.stale
        case .project(let id):
            return Selection(project: project, rows: catalog.taskIDs.compactMap { found[$0] },
                             paths: [try path(from: projects[id]) { folders[$0] }])
        }
    }

    func resolve(enabled: Bool, version current: UUID, items: [PlanItem], catalog: OmniCatalog?,
                 preferences: PlanPreferences, expected: PlanItem? = nil) throws -> Preview {
        guard route.taskID != nil, let row = try selection(enabled: enabled, version: current, items: items,
            catalog: catalog, preferences: preferences, expected: expected).rows.first else { throw PlanArchivePolicy.stale }
        return row
    }
}

extension OmniCompanionRequest {
    @MainActor func localPreview(store: PlanStore, enabled: Bool, expected: PlanItem? = nil) async throws -> Preview {
        guard route.taskID != nil, let row = try await localSelection(store: store, enabled: enabled,
            expected: expected).rows.first else { throw PlanArchivePolicy.stale }
        return row
    }

    /// Recheck disk revision after validating a value snapshot off the main actor.
    @MainActor func localSelection(store: PlanStore, enabled: Bool, expected: PlanItem? = nil) async throws -> Selection {
        try Task.checkCancellation()
        guard enabled, version == store.generation, store.issue == nil, store.taskLinks.issue == nil else {
            throw PlanArchivePolicy.stale
        }
        let links = store.taskLinks.items
        let items = store.items, preferences = store.preferences, catalog = store.catalog
        let checkPlan = store.reviewRevisionCheck(), checkLinks = store.taskLinks.reviewRevisionCheck()
        let work = Task.detached(priority: .userInitiated) {
            let page = try selection(enabled: enabled, version: version, items: items, catalog: catalog,
                                     preferences: preferences, expected: expected, links: links)
            try checkPlan()
            try checkLinks()
            return page
        }
        let preview = try await withTaskCancellationHandler(operation: { try await work.value },
                                                            onCancel: { work.cancel() })
        try Task.checkCancellation()
        guard store.generation == version, store.issue == nil else { throw PlanArchivePolicy.stale }
        guard store.taskLinks.issue == nil, store.taskLinks.items == links else { throw TaskLinkArchivePolicy.stale }
        return preview
    }
}

enum OmniShortcut {
    static let action = "复制快捷指令链接"
    static let hint = "链接仅含目标标识与查看方式，可在快捷指令中用「打开 URL」查看本机记录。"
    static let copied = "已复制只读链接"
    static let unavailable = "无法复制。请核对任务、工作范围和扩展状态后重试。"
    static let failed = "剪贴板写入失败。"

    @MainActor static func copy(item: PlanItem, version: UUID, store: PlanStore,
                                authorized: () -> Bool, write: (String) -> Bool) async throws {
        guard authorized(), item.origin == .omniFocus, !item.missing,
              let key = item.remoteID, let route = OmniCompanionRoute(taskID: key) else {
            throw PlanArchivePolicy.stale
        }
        let request = OmniCompanionRequest(route: route, version: version)
        _ = try await request.localPreview(store: store, enabled: true, expected: item)
        try Task.checkCancellation()
        guard authorized(), store.generation == version else { throw PlanArchivePolicy.stale }
        try store.checkRevision(version)
        try store.taskLinks.checkRevision()
        guard write(route.address) else { throw Problem(failed) }
        PlanArchivePolicy.log.debug("Companion shortcut copied")
    }

    @MainActor static func writeToClipboard(_ address: String) -> Bool {
        let content = NSPasteboardItem()
        guard content.setString(address, forType: .string) else { return false }
        let board = NSPasteboard.general
        board.prepareForNewContents(with: .currentHostOnly)
        return board.writeObjects([content])
    }
}

extension Workspace {
    func inspectCompanion(_ route: OmniCompanionRoute) {
        guard companionEnabled else { notify(OmniCompanionRequest.unavailable); return }
        guard panel == nil, canSwitchEditor, writingReader?.writing == nil,
              !editingPlan, focusSession == nil, !omniWrites.busy,
              omniRefresh.reading == nil, !omniRefresh.requiresRefresh else {
            notify(OmniCompanionRequest.busy)
            return
        }
        guard plans.issue == nil else { notify(OmniCompanionRequest.unavailable); return }
        panel = .companion(.init(route: route, version: plans.generation))
    }
}

extension OmniCompanionRequest {
    @MainActor func current(in model: Workspace, permit: OmniAutomation.Permit) -> Bool {
        guard case .companion(let active) = model.panel, active == self else { return false }
        return permit.current && model.companionEnabled && !model.inProgress && model.canSwitchEditor &&
            model.plans.issue == nil && model.taskLinks.issue == nil && model.plans.generation == version && !model.editingPlan &&
            model.focusSession == nil && !model.omniWrites.busy && !model.omniRefresh.requiresRefresh &&
            model.omniRefresh.reading == nil && model.writingReader?.writing == nil
    }

    /// Called only on a user gesture after the panel has resolved every ID.
    /// Never trust an entry or a row supplied by a view across a scope change.
    @MainActor func checkedItem(_ row: Preview, in model: Workspace, permit: OmniAutomation.Permit) throws -> PlanItem {
        guard current(in: model, permit: permit), let catalog = model.plans.catalog,
              let item = model.plans.items.first(where: { $0.id == row.task }),
              item.reviewIdentity == row.occurrence, item.project?.id == row.projectID, item.origin == .omniFocus, !item.missing,
              item.status != .cancelled, let id = item.remoteID, catalog.completionStates?[id]?.past == false,
              ExistingTaskLink.isCurrent(id, catalog: catalog),
              !catalog.projects.contains(where: { $0.id == item.project?.id && $0.status == .dropped }),
              try model.plans.preferences.workScope.resolve(catalog: catalog).includes(item) else {
            throw PlanArchivePolicy.stale
        }
        switch route.target {
        case .tasks(let ids): guard ids.contains(id) else { throw PlanArchivePolicy.stale }
        case .folder, .perspective, .dashboard: throw PlanArchivePolicy.stale
        case .project(let key): guard item.project?.id == key else { throw PlanArchivePolicy.stale }
        }
        try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
        try model.plans.checkRevision(version)
        try model.taskLinks.checkRevision()
        let link = model.taskLinks.items.first { $0.remoteID == id }
        guard item.key == link?.key, item.anchor == link?.anchor else { throw TaskLinkArchivePolicy.stale }
        return item
    }

    @MainActor func reveal(_ entry: Entry, row: Preview?, in model: Workspace, permit: OmniAutomation.Permit) throws {
        guard current(in: model, permit: permit), model.markdownNotices[entry.id.library] == nil,
              let latest = model.materialEntry(entry.id), CitationDocument(entry: entry).matches(latest) else {
            throw ExistingTaskLink.staleDocument
        }
        if let row {
            let item = try checkedItem(row, in: model, permit: permit)
            if item.key == entry.id { return try model.revealPlan(item) }
            guard let material = item.materials?.first(where: { $0.key == entry.id }) else { throw MaterialPolicy.invalid }
            try model.revealPlan(PlanItem(title: item.title, key: material.key, anchor: material.anchor))
        } else {
            guard case .project(let key) = route.target, let catalog = model.plans.catalog,
                  let status = catalog.projects.first(where: { $0.id == key })?.status, status != .dropped,
                  try model.plans.preferences.workScope.resolve(catalog: catalog).allowsProject(key),
                  model.plans.projectDocuments[key]?.contains(entry.id) == true else { throw MaterialPolicy.invalid }
            try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
            try model.plans.checkRevision(version)
            try model.revealPlan(PlanItem(title: entry.doc.title, key: entry.id))
        }
    }
}

/// A local preview. A failed check never falls back to opening the host.
struct OmniCompanionSheet: View {
    private enum Layout {
        static let width: CGFloat = 548
        static let listHeight: CGFloat = 152
        static let detailsHeight: CGFloat = 206
        static let titleLines = 2
        static let projectLines = 2
        static let title = "OmniFocus 任务"
        static let project = "OmniFocus 项目"
        static let folder = "OmniFocus 客户文件夹"
        static let perspective = "OmniFocus 自定义透视"
        static let empty = "项目中没有可显示的当前任务。"
        static let materials = "任务资料"
        static let shared = "项目资料"
        static let inspect = "查看任务详情"
    }
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @ObservedObject private var links: TaskLinkStore
    @ObservedObject private var writes: OmniWriteback
    @Environment(\.dismiss) private var dismiss
    private let request: OmniCompanionRequest
    @UIState private var permit: OmniAutomation.Permit
    @UIState private var result: OmniCompanionRequest.Selection?
    @UIState private var selected: UUID?
    @UIState private var failed = false
    @UIState private var note: CompanionNote?
    @UIState private var confirmRefresh = false
    @UIState private var feedback: String?

    init(model: Workspace, request: OmniCompanionRequest) {
        self.model = model
        store = model.plans
        sync = model.omniRefresh
        links = model.taskLinks
        writes = model.omniWrites
        self.request = request
        _permit = UIState(initialValue: model.omniRefresh.permit)
    }

    private var valid: Bool { request.current(in: model, permit: permit) }

    private var heading: String {
        switch request.route.target {
        case .dashboard(let page): page.label
        case .folder: Layout.folder
        case .perspective: Layout.perspective
        case .project: Layout.project
        case .tasks: Layout.title
        }
    }

    var body: some View {
        Group {
            if let note {
                CompanionNoteEditor(note: note, model: model) {
                    self.note = nil
                    if note.committed { model.panel = nil }
                }.padding(PlannerLayout.margin).frame(width: Layout.width)
            } else {
                preview
            }
        }
        .confirmationDialog("完整读取 OmniFocus 并重新核对？", isPresented: $confirmRefresh) {
            Button("立即同步") { request.refresh(model, prior: result, permit: permit) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将关闭当前预览并读取完整计划。任务换期或目标变化后需要重新选择。")
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Label(heading, systemImage: "checklist").font(.title3.bold())
            if failed || !valid {
                Text(OmniCompanionRequest.unavailable).foregroundStyle(.secondary)
            } else if let result {
                content(result)
            } else {
                ProgressView("核对本机计划…")
            }
            if valid, failed || result != nil {
                HStack {
                    if let last = store.lastSync {
                        Text("上次同步 " + last.formatted()).foregroundStyle(.secondary).font(.caption)
                    }
                    Spacer()
                    Button("刷新并核对…") { confirmRefresh = true }
                }
            }
            Divider()
            HStack {
                Text(feedback ?? request.route.purpose.hint).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if valid, !failed, result != nil {
                    Button(OmniShortcut.action, action: copy).help(OmniShortcut.hint)
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: Layout.width, alignment: .leading)
        .task(id: valid) {
            guard valid, !failed else { result = nil; failed = true; feedback = nil; return }
            do {
                let access = MaterialReviewStamp(model, customer: nil)
                try access.checkAccess(model.files)
                let next = try await request.localSelection(store: store, enabled: model.companionEnabled)
                guard !Task.isCancelled, valid, !failed else { return }
                try access.checkAccess(model.files)
                selected = next.rows.first?.task
                result = next
                PlanArchivePolicy.log.debug("Companion preview loaded locally")
                try await store.monitorRevision(request.version)
            } catch {
                guard !Task.isCancelled else { return }
                invalidate()
            }
        }
        .task(id: valid) {
            guard valid, !failed else { return }
            do { try await MaterialReviewStamp(model, customer: nil).monitorAccess(model.files) }
            catch { if !Task.isCancelled { invalidate() } }
        }
        .task(id: valid) {
            guard valid, !failed else { return }
            do { try await links.monitorRevision() }
            catch {
                guard !Task.isCancelled else { return }
                invalidate()
            }
        }
    }

    @ViewBuilder private func content(_ selection: OmniCompanionRequest.Selection) -> some View {
        CompanionNavigationButtons(model: model, request: request, permit: permit)
        if let project = selection.project {
            HStack {
                Text(verbatim: project.fullName).font(.headline).lineLimit(Layout.projectLines).help(project.fullName)
                Spacer()
                Button("新建项目笔记…") { compose(.project(project)) }
                    .keyboardShortcut(request.route.purpose == .projectNote ? .defaultAction : nil)
            }
        }
        if let context = selection.context {
            if case .dashboard(let page) = request.route.target {
                if page == .today {
                    Button("打开今日任务") {
                        do {
                            guard valid else { throw OmniSafety.stale }
                            try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
                            try store.checkRevision(request.version)
                            model.panel = nil
                            model.showPlans(startToday: true)
                        } catch { invalidate() }
                    }
                } else {
                    Text(store.lastSync == nil ? "尚未完整同步" : "当前为本机同步快照")
                    if let failure = sync.lastFailure { Text(failure).foregroundStyle(.orange) }
                    if let next = sync.nextAttempt { Text("下次读取 " + next.formatted()) }
                }
            } else { Text(verbatim: context).font(.headline).lineLimit(Layout.projectLines).help(context) }
            if case .perspective(let id) = request.route.target,
               let view = store.catalog?.perspectives?.first(where: { $0.id == id }) {
                WindowTaskButton(model: model, perspective: view, customer: nil)
            }
        } else if selection.rows.isEmpty {
            Text(Layout.empty).foregroundStyle(.secondary)
        } else if selection.rows.count > 1 {
            Text("任务 \(selection.rows.count) 项").font(.subheadline)
            List(selection.rows, id: \.task, selection: $selected) { item in
                HStack {
                    Text(verbatim: item.title).lineLimit(1).help(item.title)
                    Spacer()
                    Text(item.status.label).foregroundStyle(.secondary)
                }
            }.frame(height: Layout.listHeight)
        }
        ScrollView {
            VStack(alignment: .leading, spacing: PlannerLayout.gap) {
                if let row = selection.row(selected) {
                    HStack {
                        Text(verbatim: row.title).font(.headline).lineLimit(Layout.titleLines).help(row.title)
                        Spacer()
                        Button(Layout.inspect) { inspect(row) }
                    }
                    if selection.project == nil, let project = row.project {
                        Text(verbatim: project).lineLimit(Layout.projectLines).foregroundStyle(.secondary).help(project)
                    }
                    HStack {
                        Button(CompanionNote.UI.action) { compose(.task(row)) }
                            .keyboardShortcut(request.route.purpose == .taskNote ? .defaultAction : nil)
                        if row.status == .todo || row.status == .doing {
                            Button("打开专注面板") {
                                do { try request.enterFocus(row, model: model, permit: permit) }
                                catch { invalidate() }
                            }.keyboardShortcut(request.route.purpose == .focus ? .defaultAction : nil)
                        }
                    }
                    LabeledContent("状态", value: row.status.label)
                    if let planned = row.planned {
                        LabeledContent("本机计划日", value: PlanReport.Format.date(planned))
                    }
                    if let due = row.due {
                        LabeledContent("截止时间", value: PlanReport.Format.date(due, time: true))
                    }
                    documents(store.materialIndex.documents(for: row.task), row: row)
                }
                if let project = selection.project {
                    documents(store.projectDocuments[project.id] ?? [], row: nil)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: Layout.detailsHeight)
    }

    @ViewBuilder private func documents(_ keys: [EntryKey], row: OmniCompanionRequest.Preview?) -> some View {
        if !keys.isEmpty {
            Text(row == nil ? Layout.shared : Layout.materials).font(.subheadline.bold())
            ForEach(keys, id: \.self) { key in
                if model.markdownNotices[key.library] == nil, let entry = model.materialEntry(key),
                   CitationDocument(entry: entry).stable {
                    Button {
                        do { try request.reveal(entry, row: row, in: model, permit: permit) }
                        catch { invalidate() }
                    } label: {
                        Text(verbatim: entry.libraryName + PlanPolicy.separator + entry.doc.title).lineLimit(1)
                    }.buttonStyle(.link)
                } else {
                    Text(MaterialPolicy.unavailable).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func compose(_ target: CompanionNote.Target) {
        do { note = try CompanionNote(model: model, request: request, permit: permit, target: target) }
        catch { feedback = (error as? Problem)?.message ?? CompanionNote.UI.unavailable }
    }

    private func inspect(_ row: OmniCompanionRequest.Preview) {
        do {
            let item = try request.checkedItem(row, in: model, permit: permit)
            model.panel = nil
            model.showPlans(seed: item, inspecting: true)
        } catch { invalidate() }
    }

    private func copy() {
        do {
            guard valid, !failed, result != nil else { throw PlanArchivePolicy.stale }
            try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
            try store.checkRevision(request.version)
            try links.checkRevision()
            feedback = OmniShortcut.writeToClipboard(request.route.address) ? OmniShortcut.copied : OmniShortcut.failed
        } catch { invalidate() }
    }

    private func invalidate() {
        result = nil
        failed = true
        feedback = nil
        PlanArchivePolicy.log.warning("Companion preview unavailable or stale")
    }
}
