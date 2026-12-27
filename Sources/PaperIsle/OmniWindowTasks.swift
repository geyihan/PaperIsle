import SwiftUI
import Foundation
import IsleCore
import OSLog

/// A point-in-time view of the current outline, never an evaluation of the
/// perspective's rules. The script omits text and skips the project root.
struct OmniWindowTasks: Sendable {
    enum UI {
        static let label = "核对窗口任务"
        static let hint = "仅核对当前自定义透视窗口中的任务。受宿主筛选、聚焦与本机工作范围限制，不代表透视全部成员。"
        static let unavailable = "无法核对。请确认 OmniFocus 只打开一个文稿窗口，且已切换到这个透视。"
        static let limited = "有任务无法核实。请先完整同步，再重新核对窗口。"
        static let empty = "当前范围内没有可显示的窗口任务。"
        static let maxNodes = PlanPolicy.maxItems + OmniCatalog.maxProjects
        static let height: CGFloat = 406
        static let width: CGFloat = 520
    }
    static let expression = #"""
    function (id) {
        const fail = () => JSON.stringify(null)
        try {
            const win = document.windows[0]
            const current = () => document.windows.length === 1 && document.windows[0] === win &&
                win.perspective && win.perspective.identifier === id
            if (!current() || !Perspective.Custom.byIdentifier(id)) return fail()
            const root = win.content.rootNode, results = [], seen = new Map()
            let count = 0
            root.apply(node => {
                if (++count > \#(UI.maxNodes)) throw Error()
                const item = node.object
                if (!(item instanceof Task) || item.project != null) return
                const key = item.id.primaryKey
                if (typeof key !== 'string' || !key.length || key.length > \#(TaskLinkPolicy.maxID) ||
                    /[^A-Za-z0-9_.-]/.test(key)) throw Error()
                const modified = item.modified == null ? null : item.modified.getTime()
                if (modified !== null && (!Number.isSafeInteger(modified) || modified < 0)) throw Error()
                if (seen.has(key)) {
                    if (seen.get(key) !== modified) throw Error()
                    return
                }
                if (seen.size >= \#(PlanPolicy.maxRemote)) throw Error()
                seen.set(key,modified)
                results.push([key, modified])
            })
            return current() ? JSON.stringify([id,results]) : fail()
        } catch (_) { return fail() }
    }
    """#

    private struct Receipt: Decodable {
        let id: String
        let entries: [(String, Int64?)]
        init(from decoder: Decoder) throws {
            var root = try decoder.unkeyedContainer()
            id = try root.decode(String.self)
            var list = try root.nestedUnkeyedContainer()
            guard root.isAtEnd, (list.count ?? .zero) <= PlanPolicy.maxRemote else { throw OmniWindowPolicy.changed }
            var seen = Set<String>(), rows = [(String, Int64?)]()
            while !list.isAtEnd {
                try Task.checkCancellation()
                var pair = try list.nestedUnkeyedContainer()
                let key = try pair.decode(String.self)
                let modified = try pair.decode(Int64?.self)
                guard pair.isAtEnd, TaskLinkPolicy.validID(key), seen.insert(key).inserted,
                      modified ?? .zero >= .zero, rows.count < PlanPolicy.maxRemote else { throw OmniWindowPolicy.changed }
                rows.append((key, modified))
            }
            entries = rows
        }
    }

    let rows: [OmniCompanionRequest.Preview]
    let incomplete: Bool
    let captured = Date()

    init(_ bytes: Data, id: String, catalog: OmniCatalog, items: [PlanItem],
         scope: PlanWorkScope, customer: OmniCustomerScope?) throws {
        guard bytes.count <= OmniWindowPolicy.outputLimit, items.count <= PlanPolicy.maxItems,
              catalog.taskIDs.count <= PlanPolicy.maxRemote, OmniPerspectivePolicy.valid(id),
              catalog.capabilities?.supports(.perspectives) == true,
              catalog.perspectives?.contains(where: { $0.id == id }) == true,
              let states = catalog.completionStates else { throw OmniWindowPolicy.changed }
        let receipt = try JSONDecoder().decode(Receipt.self, from: bytes)
        guard receipt.id == id else { throw OmniWindowPolicy.changed }
        try catalog.validate(items: items)
        let work = try scope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        var branch: OmniFolderIndex.Resolution?
        if let customer {
            guard let resolved = try OmniFolderIndex(catalog: catalog, work: work).resolve(customer) else {
                throw OmniFolderIndex.unavailable
            }
            branch = resolved
        }
        let dropped = Set(catalog.projects.lazy.filter { $0.status == .dropped }.map(\.id))
        var index = [String: PlanItem]()
        for item in items where item.origin == .omniFocus {
            try Task.checkCancellation()
            guard let key = item.remoteID, index.updateValue(item, forKey: key) == nil else {
                throw PlanArchivePolicy.invalidSync
            }
        }
        var visible = [OmniCompanionRequest.Preview](), partial = false
        for (key, modified) in receipt.entries {
            try Task.checkCancellation()
            guard let item = index[key], let state = states[key] else { partial = true; continue }
            guard work.includes(item), branch?.includes(item) != false,
                  !item.missing, item.status != .cancelled, !state.past,
                  item.project.map({ !dropped.contains($0.id) }) ?? true,
                  ExistingTaskLink.isCurrent(key, catalog: catalog) else { continue }
            guard let modified, modified == state.modified else { partial = true; continue }
            visible.append(.init(task: item.id, occurrence: item.reviewIdentity, title: item.title,
                                 project: item.project?.fullName, status: item.status, planned: item.planned, due: item.due, projectID: item.project?.id))
        }
        rows = visible
        incomplete = partial
    }
}

struct OmniWindowTaskSheet: View {
    private typealias UI = OmniWindowTasks.UI
    @ObservedObject private var model: Workspace
    @ObservedObject private var store: PlanStore
    @ObservedObject private var sync: OmniRefreshController
    @Environment(\.dismiss) private var dismiss
    @UIState private var result: OmniWindowTasks?
    @UIState private var error: String?
    @UIState private var refresh = UUID()
    @UIState private var version: UUID
    @UIState private var permit: OmniAutomation.Permit
    let perspective: OmniCatalog.Perspective
    let customer: OmniCustomerScope?

    init(model: Workspace, perspective: OmniCatalog.Perspective, customer: OmniCustomerScope?) {
        self.model = model
        store = model.plans
        sync = model.omniRefresh
        self.perspective = perspective
        self.customer = customer
        _version = UIState(initialValue: model.plans.generation)
        _permit = UIState(initialValue: model.omniRefresh.permit)
    }

    private var valid: Bool {
        model.companionEnabled && permit.current && store.generation == version && store.issue == nil &&
            !sync.requiresRefresh && sync.reading == nil && !model.inProgress && !model.omniWrites.busy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: PlannerLayout.gap) {
            if valid {
                Text(verbatim: perspective.name).font(.headline).lineLimit(2)
                Text(UI.hint).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.orange) }
                else if let result {
                    Text("窗口快照 · \(result.captured.formatted()) · \(result.rows.count) 项").font(.caption)
                    if result.incomplete { Text(UI.limited).foregroundStyle(.orange) }
                    if result.rows.isEmpty { Text(UI.empty) }
                    List(result.rows, id: \.task) { row in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(verbatim: row.title).lineLimit(2)
                                if let project = row.project { Text(verbatim: project).font(.caption).lineLimit(1) }
                            }
                            Spacer()
                            Text(row.status.label).foregroundStyle(.secondary)
                        }
                    }
                } else { ProgressView() }
            } else { Text(OmniWindowPolicy.changed.message) }
            Spacer(minLength: .zero)
            HStack {
                Button("重新核对") { refresh = UUID() }.disabled(!valid || result == nil && error == nil)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(PlannerLayout.margin)
        .frame(width: UI.width, height: UI.height)
        .task(id: refresh) { await load(refresh) }
        .task {
            do { try await MaterialReviewStamp(model, customer: customer).monitorAccess(model.files) }
            catch { if !Task.isCancelled { invalidate() } }
        }
        .task {
            do { try await store.monitorRevision(version) }
            catch { if !Task.isCancelled { invalidate() } }
        }
    }

    private func invalidate() {
        result = nil
        version = UUID()
    }

    private func load(_ token: UUID) async {
        result = nil
        error = nil
        do {
            guard valid, let catalog = store.catalog, OmniPerspectivePolicy.valid(perspective.id),
                  catalog.capabilities?.supports(.perspectives) == true,
                  catalog.perspectives?.contains(perspective) == true else { throw OmniWindowPolicy.changed }
            let items = store.items, scope = store.preferences.workScope, id = perspective.id, customer = customer
            let bytes = try await model.planner.windowAccess.perform(.contentTree, input: JSONEncoder().encode(id),
                model: model, permit: permit) {
                guard valid, token == refresh else { throw OmniWindowPolicy.changed }
            }
            let checkPlan = store.reviewRevisionCheck()
            let work = Task.detached(priority: .userInitiated) {
                let result = try OmniWindowTasks(bytes, id: id, catalog: catalog, items: items, scope: scope, customer: customer)
                try checkPlan()
                return result
            }
            let page = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
            try Task.checkCancellation()
            guard valid, token == refresh else { return }
            try MaterialReviewStamp(model, customer: customer).checkAccess(model.files)
            result = page
        } catch {
            if !Task.isCancelled, token == refresh { self.error = UI.unavailable }
        }
    }
}

struct WindowTaskButton: View {
    let model: Workspace
    let perspective: OmniCatalog.Perspective
    let customer: OmniCustomerScope?
    @UIState private var visible = false

    var body: some View {
        Button(OmniWindowTasks.UI.label) { visible = true }
            .help(OmniWindowTasks.UI.hint)
            .sheet(isPresented: $visible) {
                OmniWindowTaskSheet(model: model, perspective: perspective, customer: customer).paperTint()
            }
    }
}
