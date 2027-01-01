import Foundation
import IsleCore

extension MCPAccess {
    /// The only projection allowed in a local plan snapshot. No archive paths,
    /// task notes, source IDs, client names or document references.
    package struct PlanExport: Equatable, Sendable, Codable {
        package struct Summary: Equatable, Sendable, Codable {
            package let open: Int
            package let completed: Int

            package init(open: Int, completed: Int) {
                self.open = open
                self.completed = completed
            }
        }

        package struct Project: Equatable, Sendable, Codable, Identifiable {
            package let id: UUID
            package let title: String
            package let summary: Summary?

            package init(id: UUID, title: String, summary: Summary?) {
                self.id = id
                self.title = title
                self.summary = summary
            }
        }

        package struct Row: Equatable, Sendable, Codable, Identifiable {
            package let id: UUID
            package let project: UUID
            package let title: String
            package let completed: Bool
            package let schedule: PlanSchedule?

            package init(id: UUID, project: UUID, title: String, completed: Bool, schedule: PlanSchedule? = nil) {
                self.id = id
                self.project = project
                self.title = title
                self.completed = completed
                self.schedule = schedule
            }
        }

        package let projects: [Project]
        package let tasks: [Row]

        package init(projects: [Project], tasks: [Row]) throws {
            self.projects = projects
            self.tasks = tasks
            try validate()
        }

        private enum CodingKeys: String, CodingKey { case projects, tasks }

        package init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let groups = try fields.nestedUnkeyedContainer(forKey: .projects)
            let rows = try fields.nestedUnkeyedContainer(forKey: .tasks)
            guard let count = groups.count, count > 0, count <= PlanGrant.maxProjects,
                  let size = rows.count, size <= Policy.PlanSource.maxRemote else { throw Self.invalid }
            projects = try fields.decode([Project].self, forKey: .projects)
            tasks = try fields.decode([Row].self, forKey: .tasks)
            // Record.decode validates the cross-field rules against the actual grant.
        }

        private static let unsafe = CharacterSet.controlCharacters.union(.newlines)
        static let invalid = Problem("计划快照内容或范围无效，已停止读取。")

        private func valid(_ name: String) -> Bool {
            !name.isEmpty && name.utf8.count <= Policy.PlanSource.maxTitle * 4 &&
            name.count <= Policy.PlanSource.maxTitle && name == name.clean &&
            name.rangeOfCharacter(from: Self.unsafe) == nil
        }

        func validate(grant: PlanGrant? = nil) throws {
            let limit = Policy.PlanSource.maxRemote
            guard !projects.isEmpty, projects.count <= PlanGrant.maxProjects,
                  tasks.count <= limit else { throw Self.invalid }
            let handles = Set(projects.map(\.id))
            guard handles.count == projects.count else { throw Self.invalid }
            if let grant {
                guard grant.projects == handles, tasks.isEmpty || grant.capabilities.contains(.tasks)
                else { throw Self.invalid }
            }
            var seen = handles
            var open = [UUID: Int](), completed = [UUID: Int]()
            for task in tasks {
                try Task.checkCancellation()
                guard valid(task.title), handles.contains(task.project), seen.insert(task.id).inserted
                else { throw Self.invalid }
                if task.schedule != nil, let grant, !grant.capabilities.contains(.schedule) { throw Self.invalid }
                if task.completed { completed[task.project, default: 0] += 1 }
                else { open[task.project, default: 0] += 1 }
            }
            var remaining = limit
            for project in projects {
                guard valid(project.title) else { throw Self.invalid }
                if let grant, grant.capabilities.contains(.review) != (project.summary != nil) {
                    throw Self.invalid
                }
                guard let summary = project.summary else { continue }
                guard (0...remaining).contains(summary.open),
                      (0...(remaining - summary.open)).contains(summary.completed) else { throw Self.invalid }
                remaining -= summary.open + summary.completed
                if grant?.capabilities.contains(.tasks) == true {
                    guard summary.open == open[project.id, default: 0],
                          summary.completed == completed[project.id, default: 0] else { throw Self.invalid }
                }
            }
        }
    }

    package struct PlanSnapshot: Equatable, Sendable, Codable {
        package let grant: PlanGrant
        package let content: PlanExport
    }
}
