import Foundation
import IsleCore
    // Reject stale IDs at the mutation boundary, including dropped ancestors.
extension PlanQuadrantConfig {
    var managed: Set<String> {
        var result = Set(tagIDs.values)
        if let parentTagID { result.insert(parentTagID) }
        return result
    }

    func replacingBindings(with candidate: Self) -> Self {
        var next = self
        next.parentTagID = candidate.parentTagID
        next.tagIDs = candidate.tagIDs
        return next
    }
}

struct PlanQuadrantDirectory: Sendable {
    let choices: [PlanFacet]
    let byID: [String: PlanFacet]
    let remote: Set<String>
    let exclusive: Set<String>
    let suggestions: [PlanQuadrantConfig]
    let groups: [PlanFacet]
    private let children: [String: [PlanFacet]]
    private let local: [PlanFacet]
    private let milestone: String?
    private let disabled: Set<String>

    init(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?, filter: PlanFilter) throws {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try preferences.validate()
        let work = try preferences.workScope.resolve(catalog: catalog)
        let customer = try filter.customerResolution(in: catalog, work: work)
        let visible = try items.filter { item in
            try Task.checkCancellation()
            return !item.missing && (catalog != nil || item.origin != .omniFocus)
                && work.includes(item) && (customer?.includes(item) ?? true)
        }
        let scoped = try PlanTagTree.directory(for: visible, catalog: catalog, customer: customer, work: work)
        let tags = catalog?.tags ?? []
        let parentPaths = Set(tags.compactMap { $0.path.count > 1 ? Array($0.path.dropLast()) : nil })
        let remoteIDs = Set(tags.map(\.id))
        guard (catalog?.droppedTagIDs ?? []).isSubset(of: remoteIDs),
              (catalog?.mutuallyExclusiveTagIDs ?? []).isSubset(of: remoteIDs) else {
            throw PlanArchivePolicy.invalidSync
        }
        let dropped = catalog?.droppedTagIDs ?? []
        let blocked = Set(tags.lazy.filter { dropped.contains($0.id) }.map(\.path))
        var inactive = Set<String>()
        var directory = [String: PlanFacet]()
        var allowed = Set(scoped.map(\.id))
        let existing = Set(visible.lazy.flatMap(\.tags).map(\.id))
        allowed.formUnion(existing.intersection(remoteIDs))
        // Reuse explicitly bound IDs even when the group currently has no in-scope tasks.
        allowed.formUnion(preferences.quadrantConfig?.managed ?? [])
        var pathIDs = [[String]: String]()
        for tag in tags {
            try Task.checkCancellation()
            if !blocked.isEmpty && tag.path.indices.contains(where: { blocked.contains(Array(tag.path[...$0])) }) {
                inactive.insert(tag.id)
            }
            pathIDs[tag.path] = tag.id
            if allowed.contains(tag.id) {
                directory[tag.id] = tag
            }
        }
        let parents = Set(tags.filter { allowed.contains($0.id) }.map { Array($0.path.dropLast()) })
        for tag in tags where parents.contains(tag.path) { directory[tag.id] = tag }
        let reserved = preferences.effectiveCapacity.milestoneTagID
        if let reserved { inactive.insert(reserved) }
        let localDefaults = try PlanQuadrant.allCases.map { try PlanFacet.local($0.title) }
        for tag in visible.lazy.flatMap(\.tags) where !remoteIDs.contains(tag.id) && directory[tag.id] == nil {
            // Detached OmniFocus IDs are display-only, even when present on a local copy.
            try Task.checkCancellation()
            if tag.id.hasPrefix(PlanPolicy.localPrefix), try PlanFacet.local(tag.name) == tag {
                directory[tag.id] = tag
            }
        }
        for tag in (preferences.quadrantLocalTags ?? []) + localDefaults where !remoteIDs.contains(tag.id) {
            directory[tag.id] = tag
        }
        let available = tags.filter { directory[$0.id] != nil && !inactive.contains($0.id) }
        var childMap = [String: [PlanFacet]]()
        for tag in available {
            if let parent = pathIDs[Array(tag.path.dropLast())] { childMap[parent, default: []].append(tag) }
        }
        let bound = preferences.quadrantConfig?.managed ?? []
        let synthetic = Set(localDefaults.map(\.id)).subtracting(bound)
        let extras = directory.values.filter {
            !remoteIDs.contains($0.id) && !inactive.contains($0.id) &&
                (!synthetic.contains($0.id) || existing.contains($0.id))
        }.sorted { $0.fullName.localizedStandardCompare($1.fullName) == .orderedAscending }
        let flags = catalog?.mutuallyExclusiveTagIDs ?? []
        try Task.checkCancellation()
        suggestions = PlanQuadrantDiscovery.suggestions(tags: available, exclusive: flags)
            + PlanQuadrantDiscovery.suggestions(tags: extras, exclusive: [])
        choices = available + extras
        byID = directory
        groups = available.filter { parentPaths.contains($0.path) && childMap[$0.id] != nil }
        remote = remoteIDs
        exclusive = flags
        disabled = inactive
        milestone = reserved
        local = localDefaults
        children = childMap
    }

    var defaults: PlanQuadrantConfig {
        PlanQuadrantConfig(tagIDs: Dictionary(uniqueKeysWithValues: zip(PlanQuadrant.allCases, local.map(\.id))))
    }

    func group(_ id: String) -> PlanQuadrantConfig {
        if let candidate = suggestions.first(where: { $0.parentTagID == id }) { return candidate }
        var result = PlanQuadrantConfig(parentTagID: id)
        for tag in children[id] ?? [] {
            if let q = PlanQuadrant.matching(tag.name) {
                guard result.tagIDs[q] == nil else { return PlanQuadrantConfig(parentTagID: id) }
                result.tagIDs[q] = tag.id
            }
        }
        return result
    }

    func issue(_ id: String?) -> String? {
        guard let id else { return "未绑定标签" }
        if id == milestone { return "与里程碑标签冲突" }
        if disabled.contains(id) || byID[id] == nil { return "标签已失效或扩展已关闭" }
        return nil
    }

    func checked(_ id: String) throws -> PlanFacet {
        if let reason = issue(id) { throw Problem(reason) }
        guard let tag = byID[id] else { throw OmniWritePolicy.invalidChoice }
        return tag
    }

    func binding(_ config: PlanQuadrantConfig?, to preferences: PlanPreferences) throws -> PlanPreferences {
        var next = preferences
        next.quadrantConfig = config
        next.quadrantLocalTags = nil
        if let config {
            try config.validate()
            if let parent = config.parentTagID, !groups.contains(where: { $0.id == parent }) {
                throw OmniWritePolicy.invalidChoice
            }
            let locals = try PlanQuadrant.allCases.compactMap { q -> PlanFacet? in
                guard let id = config.tagIDs[q] else { return nil }
                let tag = try checked(id)
                return remote.contains(id) ? nil : tag
            }
            if !locals.isEmpty { next.quadrantLocalTags = locals }
        }
        try next.validate()
        return next
    }
}
