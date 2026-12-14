import Foundation
import IsleCore
import OSLog

struct OmniSavedCustomer: Identifiable, Codable, Equatable, Sendable {
    static let nameLimit = 48
    static let limit = 64
    static let nameField = "常用筛选名称"
    static let duplicate = Problem("已存在同名筛选，请使用不同的名称。")
    static let full = Problem("最多保存 \(limit) 个常用筛选。")

    let id: UUID
    let name: String
    let scope: OmniCustomerScope

    // Validate the shape, not membership. After a remote deletion the entry
    // must remain removable without invalidating the whole plan archive.
    static func validate(_ entries: [Self]) throws {
        guard entries.count <= limit else { throw full }
        var names = Set<String>(), ids = Set<UUID>()
        for entry in entries {
            try PlanPolicy.check(entry.name, nameField, limit: nameLimit)
            guard entry.name == entry.name.clean, ids.insert(entry.id).inserted else { throw PlanPolicy.invalid }
            guard names.insert(Organization.key(entry.name)).inserted else { throw duplicate }
            try entry.scope.validate()
        }
    }
}

extension PlanStore {
    /// Saved filters commit with the same revision and compare-and-swap as
    /// planner preferences. Never replace an existing entry based on its name.
    func saveCustomer(name: String, scope: OmniCustomerScope, version: UUID) throws {
        try PlanPolicy.checkInput(name, OmniSavedCustomer.nameField, limit: OmniSavedCustomer.nameLimit)
        try PlanPolicy.check(name.clean, OmniSavedCustomer.nameField, limit: OmniSavedCustomer.nameLimit)
        try scope.validate()
        try checkRevision(version)
        guard let catalog, try catalog.contains(scope) else { throw OmniFolderIndex.unavailable }
        var next = preferences, entries = next.savedCustomers ?? []
        entries.append(OmniSavedCustomer(id: UUID(), name: name.clean, scope: scope))
        next.savedCustomers = entries
        try configure(next)
        PlanArchivePolicy.log.info("Saved folder filter, count \(entries.count, privacy: .public)")
    }

    func removeCustomer(_ id: UUID, version: UUID) throws {
        try checkRevision(version)
        var next = preferences
        guard var entries = next.savedCustomers, let index = entries.firstIndex(where: { $0.id == id })
        else { throw PlanArchivePolicy.stale }
        entries.remove(at: index)
        next.savedCustomers = entries.isEmpty ? nil : entries
        try configure(next)
        PlanArchivePolicy.log.info("Removed folder filter, count \(entries.count, privacy: .public)")
    }
}

extension OmniCatalog {
    /// For an already validated snapshot, check a single action without
    /// formatting every breadcrumb again on the main thread.
    func contains(_ scope: OmniCustomerScope) throws -> Bool {
        try scope.validate()
        if let tag = scope.tagID, tags?.contains(where: { $0.id == tag }) != true { return false }
        guard let project = scope.projectID else { return folders.contains { $0.id == scope.folderID } }
        guard let folder = projects.first(where: { $0.id == project })?.folderID else { return false }
        if folder == scope.folderID { return true }
        var parents = [String: String]()
        for entry in folders { parents[entry.id] = entry.parentID }
        var current = folder
        for _ in .zero..<PlanPolicy.maxDepth {
            guard let parent = parents[current] else { return false }
            if parent == scope.folderID { return true }
            current = parent
        }
        return false
    }
}
