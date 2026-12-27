import Foundation
import SwiftUI
import OSLog
import IsleCore

/// The only externally addressable action is to inspect one synced task.
/// The identifier is opaque, case sensitive and never interpreted as a path.
struct OmniCompanionRoute: Equatable, Sendable {
    static let host = "omnifocus"
    static let endpoint = "task"
    static let prefix = "\(Desktop.scheme)://\(host)/\(endpoint)/"
    static let maxBytes = prefix.utf8.count + TaskLinkPolicy.maxID
    let taskID: String

    init?(taskID: String) {
        guard TaskLinkPolicy.validID(taskID), !TaskLinkPolicy.isOccurrenceID(taskID) else { return nil }
        self.taskID = taskID
    }

    var address: String { Self.prefix + taskID }

    init?(_ url: URL) {
        guard url.baseURL == nil else { return nil }
        let raw = url.absoluteString
        // Check the actual wire representation before any path or percent decoding.
        guard raw.utf8.count <= Self.maxBytes, raw.hasPrefix(Self.prefix) else { return nil }
        self.init(taskID: String(raw.dropFirst(Self.prefix.count)))
        guard address.utf8.elementsEqual(raw.utf8) else { return nil }
    }
}

/// The URL selects an ID, never a title, project, document, host command or permission.
struct OmniCompanionRequest: Equatable, Sendable {
    static let busy = "请先结束当前操作，再打开任务链接。"
    static let unavailable = "无法在当前工作范围内打开任务。请核对扩展开关和本机同步状态。"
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

    func resolve(enabled: Bool, version current: UUID, items: [PlanItem], catalog: OmniCatalog?,
                 preferences: PlanPreferences, expected: PlanItem? = nil) throws -> Preview {
        try Task.checkCancellation()
        guard enabled, version == current, items.count <= PlanPolicy.maxItems, let catalog,
              catalog.taskIDs.count <= PlanPolicy.maxRemote else { throw PlanArchivePolicy.stale }
        try preferences.validate()
        try catalog.validate(items: items)
        let key = route.taskID
        guard catalog.completionStates?[key]?.past == false, ExistingTaskLink.isCurrent(key, catalog: catalog)
        else { throw PlanArchivePolicy.stale }
        let scope = try preferences.workScope.resolve(catalog: catalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        var found: PlanItem?
        var ids = Set<UUID>(), occurrences = Set<UUID>()
        for row in items {
            try Task.checkCancellation()
            guard ids.insert(row.id).inserted, occurrences.insert(row.reviewIdentity).inserted else {
                throw PlanArchivePolicy.invalidSync
            }
            guard row.origin == .omniFocus, row.remoteID == key else { continue }
            guard found == nil, !row.missing, row.status != .cancelled, scope.includes(row) else {
                throw PlanArchivePolicy.stale
            }
            try row.validate()
            found = row
        }
        guard let row = found, expected == nil || expected == row else { throw PlanArchivePolicy.stale }
        if let project = row.project {
            guard let match = catalog.projects.first(where: { $0.id == project.id }), match.status != .dropped
            else { throw PlanArchivePolicy.stale }
        }
        return Preview(task: row.id, occurrence: row.reviewIdentity, title: row.title,
                       project: row.project?.fullName, status: row.status, planned: row.planned, due: row.due)
    }
}

extension OmniCompanionRequest {
    /// Validate a value snapshot off the main actor. Recheck the on-disk revision
    /// before returning to the caller, which must still check live UI authority.
    @MainActor func localPreview(store: PlanStore, enabled: Bool, expected: PlanItem? = nil) async throws -> Preview {
        try Task.checkCancellation()
        guard enabled, version == store.generation, store.issue == nil else { throw PlanArchivePolicy.stale }
        let items = store.items, preferences = store.preferences, catalog = store.catalog
        let work = Task.detached(priority: .userInitiated) {
            try resolve(enabled: enabled, version: version, items: items, catalog: catalog,
                        preferences: preferences, expected: expected)
        }
        let preview = try await withTaskCancellationHandler(operation: { try await work.value },
                                                            onCancel: { work.cancel() })
        try Task.checkCancellation()
        try store.checkRevision(version)
        return preview
    }
}

enum OmniShortcut {
    static let action = "复制快捷指令链接"
    static let hint = "链接仅含任务标识，可在快捷指令中用「打开 URL」查看本机记录。"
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

/// A local read-only preview. A failed check never falls back to opening the host.
struct OmniCompanionSheet: View {
    private enum Layout {
        static let width: CGFloat = 466
        static let titleLines = 3
        static let projectLines = 2
    }
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @Environment(\.dismiss) private var dismiss
    private let request: OmniCompanionRequest
    @UIState private var result: OmniCompanionRequest.Preview?
    @UIState private var failed = false

    init(model: Workspace, request: OmniCompanionRequest) {
        self.model = model
        store = model.plans
        sync = model.omniRefresh
        self.request = request
    }

    private var valid: Bool {
        guard case .companion(let current) = model.panel, current == request else { return false }
        return model.companionEnabled && !model.inProgress && store.issue == nil &&
            store.generation == request.version && !sync.requiresRefresh && sync.reading == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            Label("OmniFocus 任务", systemImage: "checklist").font(.title3.bold())
            if failed || !valid {
                Text(OmniCompanionRequest.unavailable).foregroundStyle(.secondary)
            } else if let row = result {
                Text(verbatim: row.title).font(.headline).lineLimit(Layout.titleLines).help(row.title)
                if let project = row.project {
                    Text(verbatim: project).lineLimit(Layout.projectLines).foregroundStyle(.secondary).help(project)
                }
                LabeledContent("状态", value: row.status.label)
                if let planned = row.planned {
                    LabeledContent("本机计划日", value: PlanReport.Format.date(planned))
                }
                if let due = row.due {
                    LabeledContent("截止时间", value: PlanReport.Format.date(due, time: true))
                }
            } else {
                ProgressView("核对本机计划…")
            }
            Divider()
            HStack {
                Text("只读预览 · 使用上次同步的数据").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: Layout.width, alignment: .leading)
        .task(id: valid) {
            guard valid, !failed else { result = nil; failed = true; return }
            let version = request.version
            do {
                let next = try await request.localPreview(store: store, enabled: model.companionEnabled)
                guard !Task.isCancelled, valid else { return }
                result = next
                PlanArchivePolicy.log.debug("Companion preview loaded locally")
                try await store.monitorRevision(version)
            } catch {
                guard !Task.isCancelled else { return }
                result = nil
                failed = true
                PlanArchivePolicy.log.warning("Companion preview unavailable or stale")
            }
        }
    }
}
