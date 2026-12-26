import AppKit
import Foundation
import IsleCore
import OSLog

/// The planner's extension gate authorizes a manual or timed read. No part of
/// the script, its arguments, or its target is supplied by a library or task.
struct OmniPlanReader: Sendable {
    typealias Transport = @Sendable () throws -> Data
    private let transport: Transport
    private static let log = Logger(subsystem: Policy.subsystem, category: "omnifocus-plan")

    init() {
        transport = {
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: OmniFocusScript.bundleID) != nil else {
                throw Failure.notInstalled
            }
            return try OmniPlanReaderScript.run()
        }
    }

    init(transport: @escaping Transport) { self.transport = transport }

    func read() async throws -> [OmniPlanRecord] {
        try await readSnapshot().items
    }

    func readSnapshot() async throws -> OmniSnapshot {
        let trace = UUID().uuidString
        Self.log.info("Plan snapshot started \(trace, privacy: .public)")
        do {
            try Task.checkCancellation()
            let bytes = try await OmniAutomation.perform { try transport() }
            try Task.checkCancellation()
            guard bytes.count <= OmniPlanReaderScript.maxBytes else { throw Failure.limit }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let response = try decoder.decode(Reply.self, from: bytes).snapshot
            try Task.checkCancellation()
            if let states = response.catalog.completionStates {
                let opaque = states.values.lazy.filter { $0.repeating && $0.recurrence == nil }.count
                if opaque > .zero {
                    Self.log.info("Plan snapshot \(trace, privacy: .public) retained \(opaque, privacy: .public) read-only repetition rules")
                }
            }
            Self.log.info("Plan snapshot received \(trace, privacy: .public), folders \(response.catalog.folders.count, privacy: .public), projects \(response.catalog.projects.count, privacy: .public), tags \(response.catalog.tags?.count ?? .zero, privacy: .public), tasks \(response.items.count, privacy: .public)")
            return response
        } catch is CancellationError {
            Self.log.info("Plan snapshot cancelled \(trace, privacy: .public)")
            throw CancellationError()
        } catch let bad as InvalidRow {
            Self.log.error("Plan snapshot rejected \(trace, privacy: .public), row \(bad.number, privacy: .public)")
            throw Problem("OmniFocus 第 \(bad.number) 条任务未通过校验。\(bad.message)已保留上次计划。")
        } catch {
            if Task.isCancelled {
                Self.log.info("Plan snapshot cancelled \(trace, privacy: .public)")
                throw CancellationError()
            }
            let failure = error as? Failure ?? .invalid
            Self.log.error("Plan snapshot failed \(trace, privacy: .public), reason \(failure.rawValue, privacy: .public)")
            throw Problem(failure.message)
        }
    }

    private struct InvalidRow: Error {
        let number: Int
        let message: String
    }

    enum Failure: String, Error, Decodable {
        case notInstalled, permission, unavailable, invalid, limit, planned
        var message: String {
            switch self {
            case .notInstalled: return "未找到 OmniFocus 4。读取计划需要 Mac 版 OmniFocus 4 Pro。"
            case .permission: return "未取得自动化权限。请在系统设置的“隐私与安全性 → 自动化”中允许纸屿控制 OmniFocus。"
            case .unavailable: return "无法读取 OmniFocus 或响应超时。请检查 OmniFocus 4 Pro 授权并打开默认数据库后重试。"
            case .invalid: return "OmniFocus 返回不完整，或项目目录、任务层级、名称、日期和标签格式异常。已保留上次计划。"
            case .limit:
                return "OmniFocus 数据超出限制。最多 \(OmniCatalog.maxFolders) 个文件夹、\(OmniCatalog.maxProjects) 个项目、\(OmniCatalog.maxTags) 个标签、\(PlanPolicy.maxRemote) 项任务，每项 \(PlanPolicy.maxTags) 个标签、\(PlanPolicy.maxDepth) 层路径，传输上限 \(OmniPlanReaderScript.maxBytes / Policy.mebibyte) MiB。已保留上次计划。"
            case .planned: return "无法读取计划日期。请检查 OmniFocus 数据库是否已支持计划日期。已保留上次计划。"
            }
        }
    }

    /// A partial import could incorrectly mark existing tasks as missing. Check
    /// the whole response before handing any records to the plan store.
    private struct Reply: Decodable {
        private enum CodingKeys: CodingKey {
            case failure, count, items, folderCount, folders, projectCount, projects, tagCount, tags,
                 mutuallyExclusiveTagIDs, droppedTagIDs, capabilities, tagMeta, perspectives, perspectiveCount
        }
        private enum RowKey: CodingKey {
            case project, planned, due, completed, parentID, folderID, displayOnly, completionState, taskMeta
        }
        let snapshot: OmniSnapshot

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            if fields.contains(.failure) {
                guard fields.allKeys.count == 1 else { throw Failure.invalid }
                throw try fields.decode(Failure.self, forKey: .failure)
            }
            func directory<Node: Decodable>(_ type: Node.Type, key: CodingKeys, total: CodingKeys,
                                             parent: RowKey? = nil, limit: Int) throws -> [Node] {
                let count = try fields.decode(Int.self, forKey: total)
                guard (0...limit).contains(count) else { throw Failure.limit }
                var rows = try fields.nestedUnkeyedContainer(forKey: key)
                guard rows.count == count else { throw Failure.invalid }
                var nodes = [Node]()
                nodes.reserveCapacity(count)
                while !rows.isAtEnd {
                    try Task.checkCancellation()
                    let row = try rows.superDecoder()
                    // A root must explicitly declare a null parent. A missing
                    // field is a partial response, not an instruction to move it.
                    if let parent, try !row.container(keyedBy: RowKey.self).contains(parent) { throw Failure.invalid }
                    nodes.append(try Node(from: row))
                }
                return nodes
            }
            let folders = try directory(OmniCatalog.Folder.self, key: .folders, total: .folderCount,
                                        parent: .parentID, limit: OmniCatalog.maxFolders)
            let directoryProjects = try directory(OmniCatalog.Project.self, key: .projects, total: .projectCount,
                                                  parent: .folderID, limit: OmniCatalog.maxProjects)
            func tagIDSet(forKey key: CodingKeys, limit: Int) throws -> Set<String>? {
                guard fields.contains(key) else { return nil }
                guard try !fields.decodeNil(forKey: key) else { throw Failure.invalid }
                var container = try fields.nestedUnkeyedContainer(forKey: key)
                var values = Set<String>()
                if let total = container.count {
                    guard (0...limit).contains(total) else { throw Failure.invalid }
                    values.reserveCapacity(total)
                }
                while !container.isAtEnd {
                    try Task.checkCancellation()
                    guard values.count < limit else { throw Failure.invalid }
                    guard try !container.decodeNil() else { throw Failure.invalid }
                    let id = try container.decode(String.self)
                    guard values.insert(id).inserted else { throw Failure.invalid }
                }
                return values
            }
            let directoryTags = try directory(PlanFacet.self, key: .tags, total: .tagCount, limit: OmniCatalog.maxTags)
            let tagPaths = try OmniCatalog.tagPaths(directoryTags)
            let mutuallyExclusiveTagIDs = try tagIDSet(forKey: .mutuallyExclusiveTagIDs, limit: directoryTags.count)
            let droppedTagIDs = try tagIDSet(forKey: .droppedTagIDs, limit: directoryTags.count)
            let count = try fields.decode(Int.self, forKey: .count)
            guard (0...PlanPolicy.maxRemote).contains(count) else { throw Failure.limit }
            var rows = try fields.nestedUnkeyedContainer(forKey: .items)
            guard rows.count == count else { throw Failure.invalid }
            var records = [OmniPlanRecord](), ids = Set<String>()
            var parents = [String: String]()
            var plannedDates = [String: Date](), projects = [String: [String]]()
            var displayOnly = Set<String>()
            var completionStates = [String: OmniCatalog.CompletionState]()
            var taskMeta = [String: OmniCatalog.TaskMeta]()
            func check(_ facet: PlanFacet, in paths: inout [String: [String]]) throws {
                if let path = paths[facet.id], path != facet.path { throw Problem("同一项目或标签出现不同路径。") }
                paths[facet.id] = facet.path
            }
            records.reserveCapacity(count)
            while !rows.isAtEnd {
                try Task.checkCancellation()
                do {
                    // A deliberate null may clear an old date or project. An
                    // omitted value is a broken reply and must not clear it.
                    let element = try rows.superDecoder()
                    let present = try element.container(keyedBy: RowKey.self)
                    guard [RowKey.project, .planned, .due, .completed, .parentID].allSatisfy(present.contains)
                    else { throw Problem("项目、父任务或日期字段缺失。") }
                    let row = try OmniPlanRecord(from: element)
                    try row.validate()
                    guard ids.insert(row.id).inserted else { throw Problem("任务标识重复。") }
                    if try present.decode(Bool.self, forKey: .displayOnly) { displayOnly.insert(row.id) }
                    if present.contains(.completionState) {
                        completionStates[row.id] = try present.decode(OmniCatalog.CompletionState.self, forKey: .completionState)
                    }
                    if present.contains(.taskMeta) {
                        taskMeta[row.id] = try present.decode(OmniCatalog.TaskMeta.self, forKey: .taskMeta)
                    }
                    parents[row.id] = try present.decodeIfPresent(String.self, forKey: .parentID)
                    if let project = row.project { try check(project, in: &projects) }
                    guard row.tags.allSatisfy({ tagPaths[$0.id] == $0.path }) else { throw Problem("标签与目录不一致。") }
                    plannedDates[row.id] = row.planned
                    records.append(row)
                } catch {
                    throw InvalidRow(number: records.count + 1,
                                     message: (error as? Problem)?.message ?? "字段缺失或类型有误。")
                }
            }
            guard fields.contains(.perspectives) == fields.contains(.perspectiveCount) else { throw Failure.invalid }
            let views = fields.contains(.perspectives) ? try directory(OmniCatalog.Perspective.self,
                key: .perspectives, total: .perspectiveCount, limit: OmniCatalog.maxPerspectives) : nil
            let tagMeta = try fields.decodeIfPresent([String: OmniCatalog.TagMeta].self, forKey: .tagMeta)
            let catalog = OmniCatalog(folders: folders, projects: directoryProjects,
                                      taskIDs: records.map(\.id), parents: parents,
                                      tags: directoryTags, plannedDates: plannedDates, displayOnly: displayOnly,
                                      completionStates: completionStates.isEmpty && !records.isEmpty ? nil : completionStates,
                                      taskMeta: taskMeta.isEmpty ? nil : taskMeta,
                                      mutuallyExclusiveTagIDs: mutuallyExclusiveTagIDs,
                                      droppedTagIDs: droppedTagIDs,
                                      capabilities: try fields.decodeIfPresent(OmniCapabilities.self, forKey: .capabilities),
                                      tagMeta: tagMeta?.isEmpty == true ? nil : tagMeta, perspectives: views)
            try catalog.validate(records: records)
            snapshot = OmniSnapshot(items: records, catalog: catalog)
        }
    }
}
