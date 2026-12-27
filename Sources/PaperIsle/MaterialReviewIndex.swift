import Foundation
import IsleCore

/// One edge per actual association. Project documents never fan out into a
/// document-by-task product, even for a project with thousands of children.
struct MaterialReviewIndex: Sendable {
    enum Owner: Hashable, Codable, Sendable {
        case task(UUID, occurrence: UUID)
        case project(String)
    }
    enum Role: String, Codable, Sendable { case primary, supplement, project }
    struct Link: Hashable, Codable, Sendable, Identifiable {
        let owner: Owner
        let role: Role
        let key: EntryKey
        var id: Self { self }
    }
    private(set) var tasks = [PlanItem]()
    private(set) var links = [Link]()
    private(set) var byDocument = [EntryKey: [Link]]()
    private(set) var byOwner = [Owner: [Link]]()
    private(set) var projects = [String: PlanFacet]()
    private(set) var taskByID = [UUID: PlanItem]()
    private(set) var members = [String: [UUID]]()
    // A tag filter hides the project's own rows. It must not make their
    // documents eligible for task suggestions again.
    private var projectKeys = [String: Set<EntryKey>]()
    private(set) var entries = [EntryKey: Entry]()
    private(set) var customerLabel: String?

    static func owner(_ item: PlanItem) -> Owner { .task(item.id, occurrence: item.reviewIdentity) }

    func excludedMaterials(for item: PlanItem) -> Set<EntryKey> {
        guard let id = item.project?.id, var keys = projectKeys[id] else { return Set(item.documentKeys) }
        keys.formUnion(item.documentKeys)
        return keys
    }

    func task(_ owner: Owner) -> PlanItem? {
        guard case .task(let id, let occurrence) = owner, let task = taskByID[id],
              task.reviewIdentity == occurrence else { return nil }
        return task
    }

    func name(_ owner: Owner) -> String {
        if case .project(let id) = owner { return projects[id]?.fullName ?? PlanPolicy.unknown }
        return task(owner)?.title ?? PlanPolicy.unknown
    }

    private mutating func insert(_ key: EntryKey, owner: Owner, role: Role) {
        let link = Link(owner: owner, role: role, key: key)
        links.append(link)
        byDocument[key, default: []].append(link)
        byOwner[owner, default: []].append(link)
    }

    init(items: [PlanItem], catalog: OmniCatalog? = nil, preferences: PlanPreferences = .init(),
         documents: [String: [EntryKey]] = [:], customer: OmniCustomerScope? = nil,
         enabled: Bool = false, shelves: [Shelf], blocked: Set<UUID> = [],
         excluding: Set<EntryKey> = []) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems, documents.count <= PlanArchivePolicy.maxProjectDocuments,
              Set(shelves.map(\.id)).count == shelves.count else { throw PlanPolicy.invalid }
        let directory = enabled ? catalog : nil
        try preferences.validate()
        try directory?.validate(items: items)
        let scope = try preferences.workScope.resolve(catalog: directory)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        var branch: OmniFolderIndex.Resolution?
        if let customer {
            guard let directory, let resolved = try OmniFolderIndex(catalog: directory, work: scope).resolve(customer)
            else { throw OmniFolderIndex.unavailable }
            branch = resolved
            customerLabel = resolved.label
        }
        let dropped = Set(directory?.projects.filter { $0.status == .dropped }.map(\.id) ?? [])
        var ids = Set<UUID>(), instances = Set<UUID>()
        var remaining = MaterialPolicy.total
        for item in items {
            try Task.checkCancellation()
            guard ids.insert(item.id).inserted, instances.insert(item.reviewIdentity).inserted else {
                throw PlanArchivePolicy.invalidSync
            }
            guard !item.missing, item.status == .todo || item.status == .doing,
                  scope.includes(item), branch?.includes(item) != false,
                  item.project.map({ !dropped.contains($0.id) }) ?? true else { continue }
            if item.origin == .omniFocus {
                guard let directory, let remote = item.remoteID,
                      directory.completionStates?[remote]?.past == false,
                      ExistingTaskLink.isCurrent(remote, catalog: directory) else { continue }
            }
            try item.validate()
            remaining -= item.materials?.count ?? 0
            guard remaining >= 0 else { throw MaterialPolicy.limit }
            tasks.append(item)
            taskByID[item.id] = item
            if let id = item.project?.id { members[id, default: []].append(item.id) }
            let owner = Self.owner(item)
            if let key = item.key, !excluding.contains(key) { insert(key, owner: owner, role: .primary) }
            for material in item.materials ?? [] where !excluding.contains(material.key) {
                insert(material.key, owner: owner, role: .supplement)
            }
        }
        if let directory {
            var capacity = PlanArchivePolicy.maxProjectDocuments
            for project in try directory.projectFacets() {
                try Task.checkCancellation()
                guard scope.allowsProject(project.id), !dropped.contains(project.id),
                      branch?.projectIDs.contains(project.id) != false,
                      let keys = documents[project.id] else { continue }
                guard keys.count <= capacity, !keys.isEmpty else { throw MaterialPolicy.invalid }
                let unique = Set(keys)
                guard unique.count == keys.count else {
                    throw MaterialPolicy.invalid
                }
                capacity -= keys.count
                projectKeys[project.id] = unique
                guard branch?.tagID == nil else { continue }
                projects[project.id] = project
                for key in keys where !excluding.contains(key) {
                    insert(key, owner: .project(project.id), role: .project)
                }
            }
        }
        for shelf in shelves where !blocked.contains(shelf.id) && shelf.mode != .example {
            var seen = Set<UUID>()
            for doc in shelf.library.documents {
                try Task.checkCancellation()
                guard seen.insert(doc.id).inserted else { throw MaterialPolicy.invalid }
                let key = EntryKey(library: shelf.id, document: doc.id)
                guard byDocument[key] != nil else { continue }
                let entry = Entry(library: shelf.library, mode: shelf.mode, doc: doc)
                if CitationDocument(entry: entry).stable { entries[key] = entry }
            }
        }
    }
}
