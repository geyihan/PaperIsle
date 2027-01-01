import Foundation
import IsleCore
import OSLog

enum PlanInsertion: Sendable {
    case child, sibling
    var title: String { self == .child ? "新建子任务…" : "新建同级任务…" }
    var saveTitle: String { self == .child ? "保存并新建子任务" : "保存并新建同级任务" }
}

/// A local UUID is never an OmniFocus identifier. Validate the entire forest
/// before using a filtered or collapsed subset for navigation or reporting.
struct LocalTaskTree: Sendable {
    enum Rule {
        static let rootDepth = 1
        static let invalid = Problem("本机任务的上级不存在、跨项目或形成循环。请核对任务层级。")
        static let tooDeep = Problem("任务层级最多 \(PlanPolicy.maxDepth) 层。移动时会一起检查下级。")
        static let inactive = Problem("已完成或已取消的任务不能添加子任务，请先重新打开上级任务。")
        static let project = Problem("父子任务须在同一项目内。可先将子任务移至顶层。")
    }

    private(set) var records = [UUID: PlanItem]()
    private(set) var children = [UUID: [UUID]]()
    private(set) var levels = [UUID: Int]()
    private(set) var heights = [UUID: Int]()

    init(_ items: [PlanItem]) throws {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        var roots = [UUID]()
        var ids = Set<UUID>()
        for item in items {
            try Task.checkCancellation()
            guard ids.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            guard item.origin == .local else {
                guard item.localParentID == nil else { throw Rule.invalid }
                continue
            }
            records[item.id] = item
            if let parent = item.localParentID {
                children[parent, default: []].append(item.id)
            } else {
                roots.append(item.id)
            }
        }
        // Breadth first bounds the walk independently of untrusted graph depth.
        // With one parent per node, missing parents and cycles are unreachable.
        var traversal = roots
        var cursor = Int.zero
        while cursor < traversal.count {
            try Task.checkCancellation()
            let id = traversal[cursor]
            cursor += Rule.rootDepth
            guard let item = records[id] else { throw Rule.invalid }
            let level: Int
            if let key = item.localParentID {
                guard let parent = records[key], let base = levels[key] else { throw Rule.invalid }
                guard parent.project?.id == item.project?.id else { throw Rule.project }
                level = base + Rule.rootDepth
            } else { level = Rule.rootDepth }
            guard level <= PlanPolicy.maxDepth else { throw Rule.tooDeep }
            levels[id] = level
            traversal.append(contentsOf: children[id] ?? [])
        }
        guard traversal.count == records.count else { throw Rule.invalid }
        for id in traversal.reversed() {
            let tallest = children[id]?.compactMap { heights[$0] }.max() ?? .zero
            heights[id] = tallest + Rule.rootDepth
        }
    }

    static func check(_ items: [PlanItem]) throws {
        if items.contains(where: { $0.localParentID != nil }) { _ = try LocalTaskTree(items) }
    }

    static func open(_ status: PlanStatus) -> Bool { status == .todo || status == .doing }

    static func canAddChild(to item: PlanItem) -> Bool {
        item.localRepeat == nil && item.scheduleParts == nil && open(item.status)
    }

    func permits(_ parent: PlanItem, for item: PlanItem) -> Bool {
        guard item.origin == .local, parent.origin == .local, parent.project?.id == item.project?.id,
              let level = levels[parent.id], Self.canAddChild(to: parent),
              level + (heights[item.id] ?? Rule.rootDepth) <= PlanPolicy.maxDepth else { return false }
        var key: UUID? = parent.id
        while let id = key {
            guard id != item.id else { return false }
            key = records[id]?.localParentID
        }
        return true
    }

    func path(to id: UUID) -> String {
        var labels = [String]()
        var cursor: UUID? = id
        while let key = cursor, let row = records[key] {
            labels.append(row.title)
            cursor = row.localParentID
        }
        return labels.reversed().joined(separator: PlanPolicy.separator)
    }

    /// Only copy organization and the plan day. Notes, completion, document
    /// links, deadlines and rescheduling history belong to the original task.
    func draft(nextTo anchor: PlanItem, insertion: PlanInsertion) throws -> PlanItem {
        guard records[anchor.id] == anchor else { throw PlanArchivePolicy.stale }
        try anchor.validate()
        let parent = insertion == .child ? anchor.id : anchor.localParentID
        if let parent {
            guard let record = records[parent], Self.canAddChild(to: record) else { throw Rule.inactive }
            guard let level = levels[parent], level < PlanPolicy.maxDepth else { throw Rule.tooDeep }
        }
        return PlanItem(title: "", planned: anchor.planned, project: anchor.project, tags: anchor.tags,
                        localParentID: parent)
    }
}
