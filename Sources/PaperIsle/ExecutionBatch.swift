import Foundation
import IsleCore

/// Bind both sides of a move to their original directory paths. The editable
/// form receives only allowed projects. The host checks the chosen paths again.
struct ExecutionRoute: Codable, Equatable, Sendable {
    struct Project: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let folders: [String]
        // Optional pre-write guard. Creating a task can itself advance the
        // project revision, so the post-write verify checks identity and path.
        var modified: Date? = nil
    }
    let source: Project?
    let destination: Project?

    func verify(_ catalog: OmniCatalog) throws {
        for expected in [source, destination].compactMap({ $0 }) {
            guard let p = catalog.projects.first(where: { $0.id == expected.id }),
                  p.status == .active, p.repeating == false, p.name == expected.name,
                  try OmniSafety.ancestry(p.id, in: catalog, scope: .init()) == expected.folders
            else { throw OmniSafety.unknown }
        }
    }

    static let script = #"""
    function executionProject(p, expected) {
        if (expected == null) return p === null
        if (!p || p.id.primaryKey !== expected.id || p.name.trim() !== expected.name ||
            !Project.Status || Project.Status.Active == null || p.status !== Project.Status.Active ||
            p.repetitionRule !== null || p.effectiveDropDate != null || p.effectiveCompletionDate != null ||
            !Array.isArray(expected.folders) || expected.folders.length > \#(PlanPolicy.maxDepth)) return false
        if (expected.modified != null) {
            const revision = p.modified ?? (p.task && p.task.modified)
            if (!Number.isFinite(expected.modified) || !revision || typeof revision.getTime !== 'function' ||
                revision.getTime() !== Math.round(expected.modified)) return false
        }
        let folder = p.parentFolder
        for (const parent of expected.folders) {
            if (!folder || folder.id.primaryKey !== parent) return false
            folder = folder.parent
        }
        return folder === null
    }
    """#
}

struct ExecutionScope: Equatable {
    let projects: [String:ExecutionRoute.Project]
    let inbox: Bool
    let tag: String?
    let label: String

    init(index: OmniTarget.Index, customer: OmniCustomerScope?) throws {
        let catalog = index.catalog
        let branch: OmniFolderIndex.Resolution?
        if let customer {
            guard let resolved = try OmniFolderIndex(catalog: catalog, work: index.work).resolve(customer)
            else { throw OmniFolderIndex.unavailable }
            branch = resolved
        } else { branch = nil }
        label = branch?.label ?? "全部工作范围"
        inbox = branch == nil && index.work.allowsProject(nil)
        tag = branch?.tagID
        var folders = [String:OmniCatalog.Folder]()
        for f in catalog.folders {
            guard folders.updateValue(f, forKey: f.id) == nil else { throw OmniSafety.stale }
        }
        var paths = [String:ExecutionRoute.Project]()
        for p in catalog.projects where p.status == .active && p.repeating == false &&
            index.work.allowsProject(p.id) && (branch?.projectIDs.contains(p.id) ?? true) {
            var ids = [String]()
            var cursor = p.folderID
            while let id = cursor {
                guard let folder = folders[id], ids.count < PlanPolicy.maxDepth, !ids.contains(id) else { throw OmniSafety.stale }
                ids.append(id)
                cursor = folder.parentID
            }
            guard paths[p.id] == nil else { throw OmniSafety.stale }
            paths[p.id] = .init(id: p.id, name: p.name, folders: ids)
        }
        projects = paths
    }

    func allows(_ project: String?) -> Bool { project.map { projects[$0] != nil } ?? inbox }

    func route(from before: OmniTaskValues?, to after: OmniTaskValues) throws -> ExecutionRoute {
        for row in [before, after].compactMap({ $0 }) {
            guard allows(row.projectID), row.recurrence == nil,
                  tag.map({ row.tagIDs.contains($0) }) ?? true else { throw OmniAction.restricted }
        }
        return .init(source: before?.projectID.flatMap { projects[$0] },
                     destination: after.projectID.flatMap { projects[$0] })
    }
}

struct ExecutionBatch {
    enum Mode: String, CaseIterable {
        case create = "创建", edit = "编辑", move = "移动", complete = "完成", reopen = "重开", drop = "放弃"
        var guidance: String {
            switch self {
            case .create: "每行一个任务，逐项确认标题和目标项目。"
            case .edit: "可修改标题、标签和日期等，保留位置、重复规则与完成状态。"
            case .move: "仅调整项目或父任务。"
            case .complete, .reopen: "仅更改完成状态。"
            case .drop: "逐项确认放弃，已核实的任务不会自动撤销。"
            }
        }
    }

    struct Row: Identifiable {
        let id: UUID
        let target: OmniTarget
        let occurrence: UUID
        let title: String
        let path: String
        let done: Bool
    }

    struct List {
        let scope: ExecutionScope
        let version: UUID
        let customer: OmniCustomerScope?
        let rows: [Row]
        let canDrop: Bool

        @MainActor init(store: PlanStore, customer: OmniCustomerScope?) throws {
            version = store.generation
            try store.checkRevision(version)
            self.customer = customer
            let index = try OmniTarget.Index(store)
            let scope = try ExecutionScope(index: index, customer: customer)
            self.scope = scope
            canDrop = index.catalog.capabilities?.supports(.drop) == true
            let directory = try OmniFacetList(index.catalog.projectFacets())
            let labels = Dictionary(uniqueKeysWithValues: directory.entries.map { ($0.id, $0.label) })
            rows = store.items.compactMap { item in
                guard let target = try? ExecutionBatch.eligible(item, scope: scope, index: index) else { return nil }
                return Row(id: item.id, target: target, occurrence: item.reviewIdentity, title: item.title,
                           path: target.project.flatMap { labels[$0] } ?? "收件箱", done: item.status == .done)
            }
        }
    }

    static let mismatch = Problem("更改超出本轮操作或客户范围，请按本轮操作核对。")
    static let empty = Problem("请选择任务或填写不重复的任务标题。")
    let mode: Mode
    let scope: ExecutionScope
    let version: UUID
    let customer: OmniCustomerScope?
    let rows: [Row]
    let titles: [String]
    var count: Int { mode == .create ? titles.count : rows.count }

    static func parse(_ input: String) throws -> [String] {
        let limit = OmniBatch.Policy.limit
        guard input.utf8.count <= limit * (PlanPolicy.maxTitle + OmniWritePolicy.one) * MemoryLayout<Unicode.Scalar>.size
        else { throw OmniBatch.Policy.limitError }
        var result = [String](), seen = Set<String>()
        for line in input.split(whereSeparator: \.isNewline) {
            let title = String(line).clean
            if title.isEmpty { continue }
            guard result.count < limit else { throw OmniBatch.Policy.limitError }
            try PlanPolicy.check(title, "任务标题", limit: PlanPolicy.maxTitle)
            guard seen.insert(title).inserted else { throw empty }
            result.append(title)
        }
        guard !result.isEmpty else { throw empty }
        return result
    }

    init(list: List, mode: Mode, selection: Set<UUID>, input: String) throws {
        self.mode = mode
        version = list.version
        customer = list.customer
        scope = list.scope
        if mode == .create {
            guard selection.isEmpty, scope.inbox || !scope.projects.isEmpty else { throw Self.mismatch }
            titles = try Self.parse(input)
            rows = []
        } else {
            guard !selection.isEmpty else { throw Self.empty }
            guard selection.count <= OmniBatch.Policy.limit else { throw OmniBatch.Policy.limitError }
            let chosen = list.rows.filter { selection.contains($0.id) }
            guard chosen.count == selection.count, chosen.allSatisfy({ $0.done == (mode == .reopen) }),
                  mode != .drop || list.canDrop else { throw Self.mismatch }
            rows = chosen
            titles = []
        }
    }

    private static func eligible(_ item: PlanItem, scope: ExecutionScope, index: OmniTarget.Index) throws -> OmniTarget {
        guard item.origin == .omniFocus, scope.allows(item.project?.id),
              scope.tag.map({ id in item.tags.contains { $0.id == id } }) ?? true,
              index.access.allows(item) else { throw OmniAction.restricted }
        let target = try index.target(item, writing: item.status != .done)
        guard !target.group, !index.access.belongsToSeries(target.id) else { throw OmniAction.restricted }
        return target
    }

    @MainActor func draft(at offset: Int, version: UUID, store: PlanStore) throws -> OmniEditDraft {
        guard (.zero..<count).contains(offset) else { throw Self.mismatch }
        try store.checkRevision(version)
        let index = try OmniTarget.Index(store)
        guard try ExecutionScope(index: index, customer: customer) == scope else { throw OmniSafety.stale }
        let target: OmniEditTarget
        if mode == .create {
            let project = customer?.projectID ?? (!scope.inbox && scope.projects.count == OmniWritePolicy.one ? scope.projects.keys.first : nil)
            target = .scheduled(project: project, tag: scope.tag, planned: nil, folderID: nil,
                                requireProject: !scope.inbox)
        } else {
            let row = rows[offset]
            guard let item = index.current[row.id], item.reviewIdentity == row.occurrence, item.title == row.title, (item.status == .done) == row.done,
                  try Self.eligible(item, scope: scope, index: index) == row.target else { throw OmniSafety.stale }
            target = .edit(item)
        }
        var form = try OmniEditDraft(target: target, catalog: index.catalog, items: store.items, version: version,
                                     work: index.work, execution: scope)
        if mode == .create { form.values.title = titles[offset] }
        else { form.routineRevision = rows[offset].target.modified }
        if mode == .complete || mode == .reopen { form.values.completed = mode == .complete }
        return form
    }

    func check(_ values: OmniTaskValues, original: OmniTaskValues?) throws {
        _ = try scope.route(from: original, to: values)
        guard var expected = original else {
            guard mode == .create, !values.completed, values.parentID == nil else { throw Self.mismatch }
            return
        }
        switch mode {
        case .edit:
            guard values.projectID == expected.projectID, values.parentID == expected.parentID,
                  !values.completed else { throw Self.mismatch }
            return
        case .move:
            expected.projectID = values.projectID
            expected.parentID = values.parentID
        case .complete, .reopen: expected.completed = mode == .complete
        case .drop: break
        case .create: throw Self.mismatch
        }
        guard expected == values else { throw Self.mismatch }
    }
}

extension OmniTaskChange {
    // Reject a mismatched result before merging the full directory. The
    // ordinary post-merge comparison still checks local projection as well.
    func verifyExecution(_ snapshot: OmniSnapshot, receipt: String) throws {
        let catalog = snapshot.catalog
        guard let row = snapshot.items.first(where: { $0.id == receipt }),
              row.status == (after.completed ? .completed : .open),
              catalog.displayOnly?.contains(receipt) == false else { throw OmniSafety.unknown }
        let meta = catalog.taskMeta?[receipt]
        let read = OmniTaskValues(title: row.title, projectID: row.project?.id, parentID: catalog.parents[receipt],
            tagIDs: row.tags.map(\.id), planned: row.planned, due: row.due, completed: row.status == .completed,
            recurrence: catalog.completionStates?[receipt]?.recurrence,
            estimatedMinutes: meta?.estimatedMinutes, flagged: meta?.flagged)
        guard read.matches(after) else { throw OmniSafety.unknown }
    }
}

/// A creation receipt by itself cannot establish that the waiting source
/// still exists or that a proposed child was inserted into the right group.
struct ReviewCreation: Codable, Sendable {
    let target: OmniTarget
    let waitingTag: String?

    func validate(_ values: OmniTaskValues) throws {
        guard !target.group, TaskLinkPolicy.validID(target.id), !TaskLinkPolicy.isOccurrenceID(target.id),
              values.projectID == target.project, !values.completed, values.recurrence == nil,
              values.parentID == (waitingTag == nil ? target.id : target.parent)
        else { throw OmniSafety.stale }
        try OmniCatalog.CompletionState.validateRevision(target.modified)
        if let waitingTag {
            guard TaskLinkPolicy.validID(waitingTag), !TaskLinkPolicy.isOccurrenceID(waitingTag),
                  !values.tagIDs.contains(waitingTag) else { throw OmniSafety.stale }
        }
    }

    func verify(_ snapshot: OmniSnapshot, created: String) throws {
        let catalog = snapshot.catalog
        guard created != target.id,
              let source = snapshot.items.first(where: { $0.id == target.id }), source.status == .open,
              source.project?.id == target.project, catalog.parents[target.id] == target.parent,
              catalog.parents[created] == (waitingTag == nil ? target.id : target.parent),
              let state = catalog.completionStates?[target.id], !state.past, !state.repeating,
              ExistingTaskLink.isCurrent(target.id, catalog: catalog) else { throw OmniSafety.unknown }
        if let waitingTag {
            guard source.tags.contains(where: { $0.id == waitingTag }),
                  catalog.tagMeta?[waitingTag]?.status == .onHold else { throw OmniSafety.unknown }
        }
    }
}
