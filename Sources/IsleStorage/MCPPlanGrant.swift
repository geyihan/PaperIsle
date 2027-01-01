import Foundation
import IsleCore

extension MCPAccess {
    /// Local snapshot metadata. Projects are newly assigned handles, never host IDs.
    /// Absence of a grant is the only representation of disabled plan access.
    package struct PlanGrant: Codable, Equatable, Sendable {
        package enum Capability: String, Codable, CaseIterable, Sendable {
            case tasks, schedule, review, proposals

            /// Scheduling data is an additional field group on a task row.
            /// Granting proposal submission never implies either read right.
            package static func valid(_ rights: Set<Self>) -> Bool {
                !rights.isEmpty && (!rights.contains(.schedule) || rights.contains(.tasks))
            }
        }

        package static let maxProjects = 128
        private static let invalid = Problem("计划授权记录无效，已停止提供计划内容。")
        private static let denied = Problem("计划未授权或授权已失效。")
        private static let currentSchema = 1
        private let schema: Int
        package let clientID: UUID
        package let clientRevision: UUID
        package let generation: UUID
        package let projects: Set<UUID>
        package let capabilities: Set<Capability>

        package init(client: Client, projects: [UUID], capabilities: [Capability]) throws {
            try self.init(clientID: client.id, clientRevision: client.revision, generation: UUID(),
                          projects: projects, capabilities: capabilities)
        }

        private init(clientID: UUID, clientRevision: UUID, generation: UUID,
                     projects: [UUID], capabilities: [Capability]) throws {
            guard !projects.isEmpty, projects.count <= Self.maxProjects,
                  !capabilities.isEmpty, capabilities.count <= Capability.allCases.count else {
                throw Self.invalid
            }
            let handles = Set(projects), rights = Set(capabilities)
            guard handles.count == projects.count, rights.count == capabilities.count,
                  Capability.valid(rights) else {
                throw Self.invalid
            }
            schema = Self.currentSchema
            self.clientID = clientID
            self.clientRevision = clientRevision
            self.generation = generation
            self.projects = handles
            self.capabilities = rights
        }

        /// Call on the freshly read grant with the current registry client, including at delivery.
        package func require(_ capability: Capability, client: Client, generation: UUID, project: UUID) throws {
            guard client.id == clientID, client.revision == clientRevision,
                  generation == self.generation, capabilities.contains(capability),
                  projects.contains(project) else { throw Self.denied }
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case schema, clientID, clientRevision, generation, projects, capabilities
        }

        private struct Field: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        package func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(schema, forKey: .schema)
            try fields.encode(clientID, forKey: .clientID)
            try fields.encode(clientRevision, forKey: .clientRevision)
            try fields.encode(generation, forKey: .generation)
            try fields.encode(projects.sorted { $0.uuidString < $1.uuidString }, forKey: .projects)
            try fields.encode(capabilities.sorted { $0.rawValue < $1.rawValue }, forKey: .capabilities)
        }

        package init(from decoder: Decoder) throws {
            do {
                let names = try decoder.container(keyedBy: Field.self).allKeys.map(\.stringValue)
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                guard Set(names) == Set(CodingKeys.allCases.map(\.rawValue)),
                      try fields.decode(Int.self, forKey: .schema) == Self.currentSchema else {
                    throw Self.invalid
                }
                let projectList = try fields.nestedUnkeyedContainer(forKey: .projects)
                let rights = try fields.nestedUnkeyedContainer(forKey: .capabilities)
                guard let count = projectList.count, count <= Self.maxProjects,
                      let size = rights.count, size <= Capability.allCases.count else { throw Self.invalid }
                try self.init(clientID: fields.decode(UUID.self, forKey: .clientID),
                              clientRevision: fields.decode(UUID.self, forKey: .clientRevision),
                              generation: fields.decode(UUID.self, forKey: .generation),
                              projects: fields.decode([UUID].self, forKey: .projects),
                              capabilities: fields.decode([Capability].self, forKey: .capabilities))
            } catch { throw Self.invalid }
        }
    }
}
