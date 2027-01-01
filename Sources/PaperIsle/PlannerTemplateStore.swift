import Foundation
import Darwin
import IsleCore
import OSLog

protocol PlannerTemplateRecord: Codable, Equatable, Identifiable, Sendable where ID == UUID {
    static var archiveFile: String { get }
    var name: String { get }
    func validate() throws
}

private enum PlannerTemplatePolicy {
    static let schema = 1
    static let maxCount = 64
    static let maxBytes = 128 * 1_024
    static let field = "模板名称"
    static let duplicateName = Problem("已有同名模板，请换一个名称。")
    static let full = Problem("此类模板最多可保存 \(maxCount) 个。")
    static let oversized = Problem("模板内容过多，未更改已保存的模板。")
    static let unavailable = Problem("模板文件内容或权限异常，无法安全读取或保存。原文件已保留。")
    static let stale = Problem("模板或所在目录已变化，请重新载入后再操作。")
    static let log = Logger(subsystem: "PaperIsle", category: "PlannerTemplate")
    enum Operation: String { case add, remove }
}

/// Keep column and view templates in separate private files. A snapshot always
/// belongs to the directory it was read from, even before the first save.
struct PlannerTemplateStore<Value: PlannerTemplateRecord>: Sendable {
    private typealias Policy = PlannerTemplatePolicy
    static var maxName: Int { TaskBoardPolicy.maxName }
    static var maxCount: Int { Policy.maxCount }
    static var maxBytes: Int { Policy.maxBytes }

    fileprivate enum ArchivePolicy: LocalArchivePolicy {
        static var file: String { Value.archiveFile }
        static var maxBytes: Int { Policy.maxBytes }
        static var unavailable: Problem { Policy.unavailable }
        static var stale: Problem { Policy.stale }
        static var requiresPrivateMode: Bool { true }
    }

    struct Snapshot: Sendable {
        let values: [Value]
        fileprivate let baseline: Data?
        fileprivate let directory: LocalArchiveFile<ArchivePolicy>.DirectoryID
    }

    private struct Archive: Codable {
        let schema: Int
        let revision: UUID
        let values: [Value]

        init(_ values: [Value]) {
            schema = Policy.schema
            revision = UUID()
            self.values = values
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            schema = try fields.decode(Int.self, forKey: .schema)
            guard schema == Policy.schema else { throw Policy.unavailable }
            revision = try fields.decode(UUID.self, forKey: .revision)
            var rows = try fields.nestedUnkeyedContainer(forKey: .values)
            guard (rows.count ?? .zero) <= Policy.maxCount else { throw Policy.full }
            var decoded = [Value]()
            while !rows.isAtEnd {
                guard decoded.count < Policy.maxCount else { throw Policy.full }
                decoded.append(try rows.decode(Value.self))
            }
            try PlannerTemplateStore.validate(decoded)
            values = decoded
        }
    }

    let home: URL

    private func file() throws -> LocalArchiveFile<ArchivePolicy> {
        typealias Path = ImportScan.Limits
        let name = Value.archiveFile
        guard !name.isEmpty, name.utf8.count <= Int(NAME_MAX),
              name != Path.dot, name != Path.parent, !name.contains(Path.root),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw Policy.unavailable }
        return try LocalArchiveFile<ArchivePolicy>(home: home)
    }

    private static func validate(_ values: [Value]) throws {
        guard values.count <= Policy.maxCount else { throw Policy.full }
        var ids = Set<UUID>(), names = Set<String>()
        for value in values {
            try PlanPolicy.check(value.name, Policy.field, limit: maxName)
            guard ids.insert(value.id).inserted else { throw Policy.stale }
            guard names.insert(Organization.key(value.name)).inserted else { throw Policy.duplicateName }
            try value.validate()
        }
    }

    func read() throws -> Snapshot {
        do {
            try Task.checkCancellation()
            let file = try file()
            let directory = try file.directoryID()
            let data = try file.read()
            let values = try data.map { try JSONDecoder().decode(Archive.self, from: $0).values } ?? []
            Policy.log.debug("Read planner templates, count=\(values.count, privacy: .public)")
            return Snapshot(values: values, baseline: data, directory: directory)
        } catch is CancellationError { throw CancellationError() }
        catch {
            Policy.log.error("Planner template archive rejected")
            throw Policy.unavailable
        }
    }

    func adding(_ value: Value, to snapshot: Snapshot) throws -> Snapshot {
        try commit(snapshot.values + [value], replacing: snapshot, operation: .add)
    }

    func removing(_ id: UUID, from snapshot: Snapshot) throws -> Snapshot {
        guard let index = snapshot.values.firstIndex(where: { $0.id == id }) else { throw Policy.stale }
        var next = snapshot.values
        next.remove(at: index)
        return try commit(next, replacing: snapshot, operation: .remove)
    }

    private func commit(_ values: [Value], replacing previous: Snapshot, operation: Policy.Operation) throws -> Snapshot {
        do {
            try Task.checkCancellation()
            let file = try file()
            guard try file.directoryID() == previous.directory else { throw Policy.stale }
            try Self.validate(values)
            let data = try JSONEncoder().encode(Archive(values))
            guard data.count <= Policy.maxBytes else { throw Policy.oversized }
            guard try JSONDecoder().decode(Archive.self, from: data).values == values else { throw Policy.unavailable }
            try Task.checkCancellation()
            try file.publish(data, replacing: previous.baseline)
            Policy.log.info("Saved planner templates, operation=\(operation.rawValue, privacy: .public), count=\(values.count, privacy: .public)")
            return Snapshot(values: values, baseline: data, directory: previous.directory)
        } catch is CancellationError { throw CancellationError() }
        catch {
            Policy.log.error("Planner template write rejected, operation=\(operation.rawValue, privacy: .public)")
            throw error as? Problem ?? Policy.unavailable
        }
    }
}
