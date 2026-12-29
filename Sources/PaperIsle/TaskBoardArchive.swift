import Foundation
import IsleCore
import OSLog

enum TaskBoardPolicy: LocalArchivePolicy {
    static let file = "task-board.json"
    static let schema = 1
    static let maxBytes = 2 * 1_024 * 1_024
    static let maxName = 24
    static let capacity = 1...PlanPolicy.maxItems
    static let unavailable = Problem("无法读取或保存任务看板。请检查文件格式、权限和磁盘空间，原文件已保留。")
    static let stale = Problem("看板或计划已变化，请重新载入后操作。")
    static let differentParent = Problem("同列排序只能调整同一上级下的任务。拖动不会更改上级。")
    static let invalidHierarchy = Problem("任务层级无效，请核对上级关系和层级深度。已保留原有任务和看板位置。")
    static let invalid = Problem("请核对列名、顺序、在制上限和标签。列名及绑定标签不能重复。")
    static let finished = "已完成"
}

enum TaskBoardLane: String, CaseIterable, Codable, Identifiable, Sendable {
    case queue, doing, waiting, review
    var id: Self { self }
    var name: String {
        switch self {
        case .queue: "待处理"
        case .doing: "进行中"
        case .waiting: "等待中"
        case .review: "待验收"
        }
    }
}

/// Only local execution identifiers are saved. A position never implies
/// completion or an external tag change. The archive has no task text.
struct TaskBoardState: Codable, Equatable, Sendable {
    struct Column: Codable, Equatable, Identifiable, Sendable {
        let id: TaskBoardLane
        var title: String
        var limit: Int?
        var tag: String?
        var positions = [UUID]()
        // Neighbours retained for sorting alone must still follow task status.
        var followsStatus: [UUID]?
    }

    var schema = TaskBoardPolicy.schema
    fileprivate(set) var revision: UUID?
    var columns = TaskBoardLane.allCases.map { Column(id: $0, title: $0.name) }

    func validate() throws {
        typealias P = TaskBoardPolicy
        guard schema == P.schema, columns.count == TaskBoardLane.allCases.count,
              Set(columns.map(\.id)) == Set(TaskBoardLane.allCases) else { throw P.invalid }
        var names: Set<String> = [Organization.key(P.finished)]
        var tags = Set<String>(), placed = Set<UUID>()
        for column in columns {
            try PlanPolicy.check(column.title, "看板列名", limit: P.maxName)
            guard names.insert(Organization.key(column.title)).inserted,
                  column.limit.map(P.capacity.contains) ?? true,
                  column.positions.count <= PlanPolicy.maxItems - placed.count else { throw P.invalid }
            if let tag = column.tag {
                guard TaskLinkPolicy.validID(tag), !TaskLinkPolicy.isOccurrenceID(tag),
                      tags.insert(tag).inserted else { throw P.invalid }
            }
            if let automatic = column.followsStatus {
                guard automatic.count <= column.positions.count,
                      Set(automatic).count == automatic.count,
                      Set(automatic).isSubset(of: Set(column.positions)) else { throw P.invalid }
            }
            for id in column.positions where !placed.insert(id).inserted { throw P.invalid }
        }
    }

    func retaining(_ live: Set<UUID>) -> Self {
        var next = self
        for i in next.columns.indices {
            next.columns[i].positions.removeAll { !live.contains($0) }
            next.columns[i].followsStatus?.removeAll { !live.contains($0) }
        }
        return next
    }
}

struct TaskBoardArchive: Sendable {
    typealias Policy = TaskBoardPolicy
    private typealias File = LocalArchiveFile<Policy>

    struct Snapshot: Sendable {
        let state: TaskBoardState
        fileprivate let baseline: Data?
    }

    let home: URL

    func read() throws -> Snapshot {
        do {
            try Task.checkCancellation()
            guard let bytes = try File(home: home).read() else {
                return Snapshot(state: .init(), baseline: nil)
            }
            let state = try JSONDecoder().decode(TaskBoardState.self, from: bytes)
            guard state.revision != nil else { throw Policy.unavailable }
            try state.validate()
            return Snapshot(state: state, baseline: bytes)
        } catch is CancellationError { throw CancellationError() }
        catch {
            PlanArchivePolicy.log.error("Task board archive rejected")
            throw Policy.unavailable
        }
    }

    func check(_ snapshot: Snapshot) throws {
        guard try File(home: home).read() == snapshot.baseline else { throw Policy.stale }
    }

    /// Compare the exact bytes, including the revision. The plan and board
    /// share a directory lock, so neither can change between checks and rename.
    @MainActor func save(_ state: TaskBoardState, replacing snapshot: Snapshot, store: PlanStore,
                         version: UUID) throws -> Snapshot {
        guard home == store.reportHome, state.revision == snapshot.state.revision else { throw Policy.stale }
        try Task.checkCancellation()
        try state.validate()
        let live = Set(store.items.map(\.reviewIdentity))
        guard live.count == store.items.count else { throw PlanArchivePolicy.invalidSync }
        var next = state.retaining(live)
        next.revision = UUID()
        let data = try JSONEncoder().encode(next)
        guard data.count <= Policy.maxBytes else { throw Policy.unavailable }
        let file = try File(home: home)
        try file.exclusively {
            try Task.checkCancellation()
            try store.checkRevision(version)
            try file.replaceLocked(data, replacing: snapshot.baseline)
        }
        PlanArchivePolicy.log.info("Task board saved, columns \(next.columns.count, privacy: .public)")
        return Snapshot(state: next, baseline: data)
    }
}
