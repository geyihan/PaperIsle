import Foundation
import IsleCore

/// Advisory only. Neither these rows nor their absence can release a write
/// reservation. Resolve names against the current plan and the exact instance.
struct OmniSyncRecovery: Codable, Equatable, Sendable, Identifiable {
    enum Policy: LocalArchivePolicy {
        static let file = "omnifocus-review.state"
        static let maxBytes = 32 * 1024
        static let schema = 1
        static let unavailable = Problem("无法读取写入核对明细。请在 OmniFocus 检查后手动同步。")
        static let stale = OmniWriteCheckpoint.Policy.stale
        static let empty = OmniWriteCheckpoint.Policy.ready
    }

    enum Operation: String, Codable, Sendable {
        case edit, completion, batch, action, board, creation, project, tags, waiting

        var title: String {
            switch self {
            case .edit: "编辑任务"
            case .completion: "更改完成状态"
            case .batch: "批量改期"
            case .action: "任务操作"
            case .board: "看板换标"
            case .creation: "创建任务"
            case .project: "项目操作"
            case .tags: "更新标签组"
            case .waiting: "完成并等待"
            }
        }

        var count: ClosedRange<Int> {
            switch self {
            case .batch: OmniWritePolicy.one...OmniBatch.Policy.limit
            case .creation, .project, .tags, .waiting: Int.zero...Int.zero
            case .edit, .completion, .action, .board: OmniWritePolicy.one...OmniWritePolicy.one
            }
        }
    }

    struct Subject: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let instance: UUID
        var state: OmniBatch.State

        init(_ item: PlanItem) {
            id = item.id
            instance = item.reviewIdentity
            state = .unknown
        }
    }

    private typealias File = LocalArchiveFile<Policy>
    private let schema: Int
    let id: UUID
    let operation: Operation
    private(set) var subjects: [Subject]

    init(token: Data, operation: Operation, items: [PlanItem]) throws {
        guard token.count == OmniWriteCheckpoint.Policy.maxBytes,
              let text = String(data: token, encoding: .utf8), let id = UUID(uuidString: text),
              text == id.uuidString, operation.count.contains(items.count),
              items.allSatisfy({ !$0.missing && $0.origin == .omniFocus && $0.remoteID.map(TaskLinkPolicy.validID) == true })
        else { throw Policy.unavailable }
        self.id = id
        schema = Policy.schema
        self.operation = operation
        subjects = items.map(Subject.init)
        try validate()
    }

    private func validate() throws {
        guard schema == Policy.schema, operation.count.contains(subjects.count),
              Set(subjects.map(\.id)).count == subjects.count,
              Set(subjects.map(\.instance)).count == subjects.count,
              operation == .batch || subjects.allSatisfy({ $0.state == .unknown })
        else { throw Policy.unavailable }
        // A host batch stops at its first unattempted entry.
        if let first = subjects.firstIndex(where: { $0.state == .untouched }),
           !subjects[first...].allSatisfy({ $0.state == .untouched }) { throw Policy.unavailable }
    }

    func recording(_ states: [UUID: OmniBatch.State]) throws -> Self {
        guard operation == .batch, states.count == subjects.count else { throw Policy.unavailable }
        var updated = self
        for index in subjects.indices {
            guard let state = states[subjects[index].id] else { throw Policy.unavailable }
            updated.subjects[index].state = state
        }
        try updated.validate()
        return updated
    }

    /// Do not project a replaced active occurrence onto an older request.
    func matching(_ items: [PlanItem]) throws -> [UUID: PlanItem] {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        let wanted = Set(subjects.map(\.id))
        var matches = [UUID: PlanItem]()
        for item in items where wanted.contains(item.id) {
            guard item.origin == .omniFocus, matches.updateValue(item, forKey: item.id) == nil
            else { throw PlanArchivePolicy.invalidSync }
        }
        for subject in subjects where matches[subject.id]?.reviewIdentity != subject.instance {
            matches.removeValue(forKey: subject.id)
        }
        return matches
    }

    private func bytes() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    private static func decode(_ bytes: Data?) throws -> Self? {
        guard let bytes, bytes != Policy.empty else { return nil }
        guard let record = try? JSONDecoder().decode(Self.self, from: bytes),
              (try? record.bytes()) == bytes else { throw Policy.unavailable }
        return record
    }

    static func read(home: URL, token: Data) throws -> Self? {
        guard let record = try decode(File(home: home).read()), Data(record.id.uuidString.utf8) == token
        else { return nil }
        return record
    }

    /// All changes occur while holding the OmniFocus lease. A stale or damaged
    /// hint must never overwrite a newer reservation or block manual recovery.
    func save(home: URL, replacing prior: Self? = nil) throws {
        let file = try File(home: home)
        let existing = try file.read()
        let record = try Self.decode(existing)
        guard prior == nil || record == prior,
              try OmniWriteCheckpoint(home: home).pending() == Data(id.uuidString.utf8)
        else { throw Policy.stale }
        try file.publish(bytes(), replacing: existing)
    }

    func clear(home: URL) throws {
        try File(home: home).publish(Policy.empty, replacing: bytes())
    }
}
