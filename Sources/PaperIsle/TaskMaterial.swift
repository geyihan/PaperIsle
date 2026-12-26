import Foundation
import IsleCore

/// Supplemental references live only in the local plan. The primary key is still
/// authoritative for Markdown line updates and the OmniFocus receipt archive.
struct TaskMaterial: Codable, Equatable, Identifiable, Sendable {
    let key: EntryKey
    let anchor: Clipping?
    var id: EntryKey { key }

    func validate() throws {
        if let anchor {
            try anchor.validate()
            guard anchor.key == key, anchor.note.isEmpty else { throw TaskLinkArchivePolicy.invalidAnchor }
        }
    }
}

struct CustomerDirectory: Codable, Hashable, Sendable {
    let library: UUID
    let folder: UUID

    static func validate(_ bindings: [String: [Self]]) throws {
        var remaining = MaterialPolicy.total
        guard bindings.count <= remaining else { throw MaterialPolicy.limit }
        for (id, folders) in bindings {
            guard TaskLinkPolicy.validID(id), !folders.isEmpty, folders.count <= remaining,
                  folders.count <= MaterialPolicy.perCustomer, Set(folders).count == folders.count
            else { throw MaterialPolicy.invalid }
            remaining -= folders.count
        }
    }
}

enum MaterialPolicy {
    static let perTask = 32
    static let perCustomer = 32
    static let total = PlanPolicy.maxItems * 4
    static let limit = Problem("每项任务最多添加 \(perTask) 篇补充资料，每个客户最多绑定 \(perCustomer) 个目录。请检查关联总数。")
    static let invalid = Problem("资料重复、来源已变化或关联无效，请重新选择。")
    static let unavailable = "资料已删除或知识库未挂载"
    static let pending = "任务、来源或目录已变化，请重新打开。"
}

extension PlanItem {
    var documentKeys: [EntryKey] {
        var keys = key.map { [$0] } ?? []
        for material in materials ?? [] where material.key != key { keys.append(material.key) }
        return keys
    }

    var canAddMaterials: Bool {
        !missing && (origin != .omniFocus || ExistingTaskLink.canAttach(self))
    }

    func validateMaterials() throws {
        guard let materials else { return }
        guard !materials.isEmpty, materials.count <= MaterialPolicy.perTask else { throw MaterialPolicy.limit }
        var seen = Set<EntryKey>()
        for link in materials {
            guard link.key != key, seen.insert(link.key).inserted else { throw MaterialPolicy.invalid }
            try link.validate()
        }
    }

    mutating func appendMaterials(_ links: [TaskMaterial]) throws {
        guard !links.isEmpty, canAddMaterials, links.count <= MaterialPolicy.perTask else { throw MaterialPolicy.invalid }
        var updated = self
        updated.materials = (materials ?? []) + links
        try updated.validateMaterials()
        self = updated
    }
}

enum MaterialUpgradeBackup: LocalArchivePolicy {
    static let file = "plans-before-0.66.0.json"
    static let maxBytes = PlanArchivePolicy.maxBytes
    static let unavailable = Problem("无法保留关联资料升级前的计划备份，未改写本机计划。")
    static let stale = unavailable
}
