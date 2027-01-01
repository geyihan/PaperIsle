import Foundation
import IsleCore

/// Ordered local metadata. Only the ordered records are persisted. The two
/// lookup tables are rebuilt together after a validated edit or decode.
struct ProjectHeadings: Codable, Equatable, Sendable {
    static let titleLimit = 64
    static let unassignedTitle = "未分节"
    private enum Policy {
        static let field = "分节名称"
        static let reserved = Problem("“未分节”用于没有分节的任务，请换一个名称。")
        static let duplicate = Problem("项目内已有同名分节。")
        static let full = Problem("最多可创建 \(PlanPolicy.maxPreferences) 个项目分节。")
        static let invalid = Problem("分节或任务归属无效，请重新打开项目。")
        static let boundary = Problem("分节已在项目的最前或最后，无法继续移动。")
    }

    struct Heading: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let projectID: String
        fileprivate(set) var title: String
        fileprivate(set) var members: [UUID]

        fileprivate init(projectID: String, title: String) {
            id = UUID()
            self.projectID = projectID
            self.title = title
            members = []
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(UUID.self, forKey: .id)
            projectID = try fields.decode(String.self, forKey: .projectID)
            title = try fields.decode(String.self, forKey: .title)
            var ids = try fields.nestedUnkeyedContainer(forKey: .members)
            guard (ids.count ?? .zero) <= PlanPolicy.maxItems else { throw Policy.invalid }
            members = []
            while !ids.isAtEnd {
                guard members.count < PlanPolicy.maxItems else { throw Policy.invalid }
                members.append(try ids.decode(UUID.self))
            }
        }
    }

    enum Move: Sendable { case up, down }
    enum Edit: Sendable {
        case create(String, member: UUID?)
        case rename(UUID, String)
        case move(UUID, Move)
        case delete(UUID)
        case assign(UUID, to: UUID?)
    }

    private enum CodingKeys: CodingKey { case headings }
    let headings: [Heading]
    private let byProject: [String: [Int]]
    private let byMember: [UUID: Int]

    init() {
        headings = []
        byProject = [:]
        byMember = [:]
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        var entries = try fields.nestedUnkeyedContainer(forKey: .headings)
        guard (entries.count ?? .zero) <= PlanPolicy.maxPreferences else { throw Policy.full }
        var rows = [Heading](), remaining = PlanPolicy.maxItems
        while !entries.isAtEnd {
            guard rows.count < PlanPolicy.maxPreferences else { throw Policy.full }
            let row = try entries.decode(Heading.self)
            guard row.members.count <= remaining else { throw Policy.invalid }
            remaining -= row.members.count
            rows.append(row)
        }
        try self.init(validating: rows)
    }

    static func checkTitle(_ title: String) throws {
        try PlanPolicy.check(title, Policy.field, limit: titleLimit)
        guard Organization.key(title) != Organization.key(unassignedTitle) else { throw Policy.reserved }
    }

    private init(validating rows: [Heading]) throws {
        guard rows.count <= PlanPolicy.maxPreferences else { throw Policy.full }
        var ids = Set<UUID>(), names = [String: Set<String>]()
        var projects = [String: [Int]](), members = [UUID: Int]()
        for (offset, row) in rows.enumerated() {
            guard TaskLinkPolicy.validID(row.projectID), ids.insert(row.id).inserted,
                  row.members.count <= PlanPolicy.maxItems - members.count else { throw Policy.invalid }
            try Self.checkTitle(row.title)
            guard names[row.projectID, default: []].insert(Organization.key(row.title)).inserted else {
                throw Policy.duplicate
            }
            projects[row.projectID, default: []].append(offset)
            for id in row.members {
                guard members.updateValue(offset, forKey: id) == nil else { throw Policy.invalid }
            }
        }
        headings = rows
        byProject = projects
        byMember = members
    }

    // All construction paths check the records. In preferences, absence of
    // headings is represented by nil and must not upgrade the archive format.
    func validate() throws {
        guard !headings.isEmpty else { throw Policy.invalid }
    }

    func headings(in projectID: String) -> [Heading] {
        (byProject[projectID] ?? []).map { headings[$0] }
    }

    func heading(for item: PlanItem) -> Heading? {
        guard let offset = byMember[item.reviewIdentity],
              headings[offset].projectID == item.project?.id else { return nil }
        return headings[offset]
    }

    // Inherit the current section only within the same project. A batch
    // completion rebuilds the heading indexes once, regardless of its size.
    func assigningNextOccurrences(_ pairs: [(current: PlanItem, next: PlanItem)]) throws -> Self {
        var rows = headings
        var changed = false
        for pair in pairs {
            try Task.checkCancellation()
            guard let index = byMember[pair.current.reviewIdentity],
                  rows[index].projectID == pair.current.project?.id,
                  pair.current.project?.id == pair.next.project?.id else { continue }
            rows[index].members.append(pair.next.reviewIdentity)
            changed = true
        }
        return changed ? try Self(validating: rows) : self
    }

    func applying(_ edit: Edit, in projectID: String) throws -> Self {
        guard TaskLinkPolicy.validID(projectID) else { throw Policy.invalid }
        var rows = headings
        let positions = byProject[projectID] ?? []
        func index(_ id: UUID) throws -> Int {
            guard let offset = positions.first(where: { headings[$0].id == id }) else { throw Policy.invalid }
            return offset
        }
        func assign(_ member: UUID, to destination: Int?) throws {
            let previous = byMember[member]
            if previous == destination { return }
            if let previous {
                guard rows[previous].projectID == projectID else { throw Policy.invalid }
                rows[previous].members.removeAll { $0 == member }
            }
            if let destination { rows[destination].members.append(member) }
        }
        switch edit {
        case .create(let title, let member):
            guard rows.count < PlanPolicy.maxPreferences else { throw Policy.full }
            try Self.checkTitle(title)
            let destination = rows.endIndex
            rows.append(Heading(projectID: projectID, title: title))
            if let member { try assign(member, to: destination) }
        case .rename(let id, let title):
            rows[try index(id)].title = title
        case .move(let id, let direction):
            let from = try index(id)
            let to = direction == .up ? positions.last { $0 < from } : positions.first { $0 > from }
            guard let to else { throw Policy.boundary }
            rows.swapAt(from, to)
        case .delete(let id):
            rows.remove(at: try index(id))
        case .assign(let member, let target):
            try assign(member, to: target.map(index))
        }
        return try Self(validating: rows)
    }

    /// Prune only against the full source after a successful task change.
    /// A filtered page never determines what will be kept in the archive.
    func retaining(_ items: [PlanItem], projects: Set<String>) throws -> Self? {
        var keep = Set<UUID>()
        for item in items where heading(for: item) != nil { keep.insert(item.reviewIdentity) }
        if headings.isEmpty { return nil }
        if keep.count == byMember.count && byProject.keys.allSatisfy(projects.contains) { return self }
        var rows = headings.filter { projects.contains($0.projectID) }
        guard !rows.isEmpty else { return nil }
        for offset in rows.indices {
            rows[offset].members.removeAll { !keep.contains($0) }
        }
        // Only records and memberships were removed from a valid value.
        return try Self(validating: rows)
    }

    /// Preserve the caller's order within each section and skip empty sections.
    func groups<Element>(_ rows: [Element], in projectID: String, item: KeyPath<Element, PlanItem>)
        -> [(heading: Heading?, rows: [Element])] {
        var buckets = [UUID: [Element]](), unassigned = [Element]()
        for row in rows {
            let task = row[keyPath: item]
            guard task.project?.id == projectID else { continue }
            if let heading = heading(for: task) { buckets[heading.id, default: []].append(row) }
            else { unassigned.append(row) }
        }
        var result = [(heading: Heading?, rows: [Element])]()
        for heading in headings(in: projectID) {
            if let matches = buckets[heading.id] { result.append((heading, matches)) }
        }
        if !unassigned.isEmpty { result.append((nil, unassigned)) }
        return result
    }
}
