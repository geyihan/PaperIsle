import Foundation
import SwiftUI
import OSLog
import IsleCore

/// Identifiers are opaque. No URL can request an edit, supply text or grant access.
struct OmniCompanionRoute: Equatable, Sendable {
    enum Target: Equatable, Sendable {
        case tasks([String])
        case project(String)
    }
    static let host = "omnifocus"
    static let endpoint = "task"
    private static let base = "\(Desktop.scheme)://\(host)/"
    static let prefix = base + endpoint + "/"
    static let selectionPrefix = base + "tasks/"
    static let projectPrefix = base + "project/"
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

    var address: String {
        switch target {
        case .tasks(let ids):
            return (ids.count == 1 ? Self.prefix : Self.selectionPrefix) + ids.joined(separator: String(Self.separator))
        case .project(let id): return Self.projectPrefix + id
        }
    }

    init?(_ url: URL) {
        guard url.baseURL == nil else { return nil }
        let raw = url.absoluteString
        guard raw.utf8.count <= Self.maxBytes else { return nil }
        if raw.hasPrefix(Self.prefix) {
            self.init(taskID: String(raw.dropFirst(Self.prefix.count)))
        } else if raw.hasPrefix(Self.selectionPrefix) {
            let suffix = raw.dropFirst(Self.selectionPrefix.count)
            self.init(taskIDs: suffix.split(separator: Self.separator, maxSplits: Self.maxSelection,
                                            omittingEmptySubsequences: false).map(String.init))
        } else if raw.hasPrefix(Self.projectPrefix) {
            self.init(projectID: String(raw.dropFirst(Self.projectPrefix.count)))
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
    }

    struct Selection: Equatable, Sendable {
        let project: PlanFacet?
        let rows: [Preview]
        private let positions: [UUID: Int]

        init(project: PlanFacet?, rows: [Preview]) {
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
        guard enabled, version == current, items.count <= PlanPolicy.maxItems, let catalog,
              catalog.taskIDs.count <= PlanPolicy.maxRemote, let completion = catalog.completionStates else {
            throw PlanArchivePolicy.stale
        }
        try preferences.validate()
        try catalog.validate(items: items)
        let scope = try preferences.workScope.resolve(catalog: catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        let dropped = Set(catalog.projects.lazy.filter { $0.status == .dropped }.map(\.id))
        let selected: Set<String>
        let project: PlanFacet?
        switch route.target {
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
                                 project: row.project?.fullName, status: row.status, planned: row.planned, due: row.due)
        }
        try Task.checkCancellation()
        switch route.target {
        case .tasks(let keys):
            let rows = try keys.map { id -> Preview in
                guard let row = found[id] else { throw PlanArchivePolicy.stale }
                return row
            }
            return Selection(project: nil, rows: rows)
        case .project:
            return Selection(project: project, rows: catalog.taskIDs.compactMap { found[$0] })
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
        let work = Task.detached(priority: .userInitiated) {
            try selection(enabled: enabled, version: version, items: items, catalog: catalog,
                        preferences: preferences, expected: expected, links: links)
        }
        let preview = try await withTaskCancellationHandler(operation: { try await work.value },
                                                            onCancel: { work.cancel() })
        try Task.checkCancellation()
        try store.checkRevision(version)
        try store.taskLinks.checkRevision()
        guard store.taskLinks.items == links else { throw TaskLinkArchivePolicy.stale }
        return preview
    }
}

enum OmniShortcut {
    static let action = "复制快捷指令链接"
    static let hint = "链接仅含任务或项目标识，可在快捷指令中用「打开 URL」查看本机记录。"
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
              item.reviewIdentity == row.occurrence, item.origin == .omniFocus, !item.missing,
              item.status != .cancelled, let id = item.remoteID, catalog.completionStates?[id]?.past == false,
              ExistingTaskLink.isCurrent(id, catalog: catalog),
              !catalog.projects.contains(where: { $0.id == item.project?.id && $0.status == .dropped }),
              try model.plans.preferences.workScope.resolve(catalog: catalog).includes(item) else {
            throw PlanArchivePolicy.stale
        }
        switch route.target {
        case .tasks(let ids): guard ids.contains(id) else { throw PlanArchivePolicy.stale }
        case .project(let key): guard item.project?.id == key else { throw PlanArchivePolicy.stale }
        }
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
        static let hint = "只读链接 · 使用上次同步的数据"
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

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Label(result?.project == nil ? Layout.title : Layout.project, systemImage: "checklist").font(.title3.bold())
            if failed || !valid {
                Text(OmniCompanionRequest.unavailable).foregroundStyle(.secondary)
            } else if let result {
                content(result)
            } else {
                ProgressView("核对本机计划…")
            }
            Divider()
            HStack {
                Text(feedback ?? Layout.hint).font(.caption).foregroundStyle(.secondary)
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
                let next = try await request.localSelection(store: store, enabled: model.companionEnabled)
                guard !Task.isCancelled, valid, !failed else { return }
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
            do { try await links.monitorRevision() }
            catch {
                guard !Task.isCancelled else { return }
                invalidate()
            }
        }
    }

    @ViewBuilder private func content(_ selection: OmniCompanionRequest.Selection) -> some View {
        if let project = selection.project {
            Text(verbatim: project.fullName).font(.headline).lineLimit(Layout.projectLines).help(project.fullName)
        }
        if selection.rows.isEmpty {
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
