import Foundation
import IsleCore

/// The project's internal view shares the delivery's observation time and leaf
/// selection. Only decisions.documents authorizes displaying source content.
struct ProjectDossier: Sendable {
    let projectID: String
    let folderPath: String?
    let delivery: ProjectDelivery
    let timeline: ProjectDossierTimeline
    let decisions: ProjectDossierDecisions
    let history: ProjectDossierHistory
    let insights: ProjectDossierInsights

    @MainActor static func load(_ model: Workspace, input: DeliveryInput, delivery proposed: ProjectDelivery,
                                access: ProjectDossierSessionGuard, pending: Set<EntryKey>) async throws -> Self {
        let store = model.plans
        guard let id = input.context.filter.projectID, let catalog = store.catalog else { throw ReportPolicy.stale }
        let items = store.items, work = store.preferences.workScope, documents = store.projectDocuments
        let home = model.files.home, links = model.taskLinks.items, shelves = model.shelves
        let blocked = Set(model.markdownNotices.keys)
        return try await MaterialReviewPage.background {
            try access.checkAccess()
            // Rebuild the whole edition. A matching project, title and total
            // alone do not authenticate the task instances or the materials.
            let delivery = try input.load()
            guard delivery.projectID == id, delivery == proposed,
                  let project = catalog.projects.first(where: { $0.id == id })
            else { throw ReportPolicy.stale }
            let path = try access.folderPath(for: project, in: catalog, filter: input.context.filter)
            let timeline = try ProjectDossierTimeline(delivery: delivery, project: project, items: items,
                                                      now: input.opened, taskMeta: catalog.taskMeta)
            try access.checkSources()
            // Ownership is checked against all associations, including hidden
            // projects, before a selected document can contribute a decision.
            let decisions = try ProjectDossierDecisions(input: input, delivery: delivery, home: home,
                catalog: catalog, work: work, documents: documents, items: items, links: links,
                shelves: shelves, blocked: blocked, pending: pending, checkAccess: access.checkAccess)
            let history = try ProjectDossierHistory(home: home, input: input, delivery: delivery,
                                                    catalog: catalog, work: work)
            let insights = try ProjectDossierInsights.build(input: input, delivery: delivery, history: history,
                                                             timeline: timeline, decisions: decisions)
            try access.checkAccess()
            return Self(projectID: id, folderPath: path, delivery: delivery, timeline: timeline,
                        decisions: decisions, history: history, insights: insights)
        }
    }
}
