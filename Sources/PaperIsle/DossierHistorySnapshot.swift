import CryptoKit
import Foundation
import IsleCore

/// Only observations and aggregate facts can cross the persistence boundary.
/// The project identity is independent of a display name and of the report day.
struct DossierHistorySnapshot: Identifiable, Equatable, Codable, Sendable {
    private typealias Rule = DossierHistoryPolicy
    var id: Date { date }
    let date, synced: Date
    let scope, members, content: Data
    let total, completed, undated, pending, overdue, milestones, moves: Int

    private struct Scope: Encodable {
        let project: String
        let created: Date?
        let branch: [String]
        let customer: String?
        let sources: CustomerSources
        let work: PlanWorkScope
    }

    private struct Member: Encodable {
        let id: UUID
        let origin: PlanOrigin
    }

    // Encode a bounded row at a time. Never retain the transient title,
    // execution ID, material references or folder path in the local file.
    private struct Facts: Encodable {
        let member: Member
        let title: String
        let planned, due, completed: Date?
        let done, overdue, milestone, extra: Bool
        let estimate: Int?
        let changes: Int
        let documents: [EntryKey]
    }

    private struct Project: Encodable {
        let name: String
        let status: OmniCatalog.ProjectStatus?
        let due: Date?
        let documents: [EntryKey]
    }

    init(context: ReportContext, delivery: ProjectDelivery, catalog: OmniCatalog,
         work: PlanWorkScope, opened: Date, synced: Date) throws {
        try Task.checkCancellation()
        try context.validate()
        try PlanPolicy.validateDate(opened)
        try PlanPolicy.validateDate(synced)
        let filter = context.filter
        try filter.validateSources()
        guard context.kind == .project, let id = filter.projectID, delivery.projectID == id,
              delivery.projectFilter == filter,
              context.zone == TimeZone.current.identifier, context.date <= opened, synced <= opened,
              delivery.records.count <= PlanPolicy.maxItems, delivery.records.count == delivery.totals.count else {
            throw Rule.stale
        }
        let access = try MeetingTaskScope(catalog: catalog, work: work, customerID: filter.folderID)
        guard let path = try access.folderPath(for: id),
              let project = catalog.projects.first(where: { $0.id == id }), project.name == delivery.name
        else { throw Rule.stale }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let identity = Scope(project: id, created: project.addedAt, branch: path, customer: filter.folderID,
                             sources: filter.sources, work: work)
        scope = try MaterialVersion.digest(encoder.encode(identity))
        var roster = SHA256(), facts = SHA256()
        // Bind both digests to this scope. Identical rosters in two filters
        // must not produce a reusable, cross-customer membership fingerprint.
        roster.update(data: scope)
        facts.update(data: scope)
        let direct = delivery.materials.filter(\.project).map(\.id)
        guard direct.count <= PlanArchivePolicy.maxProjectDocuments else { throw Rule.stale }
        let documents = direct.map { ($0.link, $0) }.sorted { $0.0 < $1.0 }.map { $0.1 }
        let header = Project(name: project.name, status: project.status, due: project.dueDate, documents: documents)
        facts.update(data: try encoder.encode(header))

        var changes = Int.zero
        let ordered = delivery.records.map { ($0.id.uuidString, $0) }.sorted { $0.0 < $1.0 }
        for (_, row) in ordered {
            try Task.checkCancellation()
            guard filter.sources.includes(row.origin),
                  (.zero...PlanPolicy.moveLimit(for: row.origin)).contains(row.changes) else { throw Rule.stale }
            changes += row.changes
            let member = Member(id: row.id, origin: row.origin)
            roster.update(data: try encoder.encode(member))
            // A future deadline can move without changing the schedule or overdue count.
            let record = Facts(member: member, title: row.title, planned: row.planned, due: row.due,
                               completed: row.completed, done: row.done, overdue: row.overdue,
                               milestone: row.milestone, extra: row.extra,
                               estimate: row.estimate, changes: row.changes, documents: row.materials)
            facts.update(data: try encoder.encode(record))
        }
        date = opened
        self.synced = synced
        members = Data(roster.finalize())
        content = Data(facts.finalize())
        total = delivery.totals.count
        completed = delivery.totals.completed
        undated = delivery.totals.undated
        pending = delivery.totals.pending
        overdue = delivery.totals.overdue
        milestones = delivery.totals.milestones
        moves = changes
        try validate()
    }

    func validate() throws {
        try PlanPolicy.validateDate(date)
        try PlanPolicy.validateDate(synced)
        guard synced <= date, [scope, members, content].allSatisfy({ $0.count == SHA256.byteCount }),
              (.zero...PlanPolicy.maxItems).contains(total),
              [completed, undated, pending, milestones].allSatisfy({ (.zero...total).contains($0) }),
              completed + undated + pending == total, (.zero...pending).contains(overdue),
              (.zero...(total * PlanPolicy.moveLimit(for: .omniFocus))).contains(moves)
        else { throw Rule.unavailable }
    }

    /// A refresh or another sync, by itself, is not a new fact.
    func hasSameFacts(as prior: Self) -> Bool {
        scope == prior.scope && members == prior.members && content == prior.content &&
        total == prior.total && completed == prior.completed && undated == prior.undated &&
        pending == prior.pending && overdue == prior.overdue && milestones == prior.milestones && moves == prior.moves
    }
}
