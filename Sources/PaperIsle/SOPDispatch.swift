import Foundation
import IsleCore
import OSLog

/// Only the project and direct ancestry of this one insertion are sent.
struct SOPWriteGuard: Codable, Equatable, Sendable {
    struct Ancestor: Codable, Equatable, Sendable {
        let id: String
        let title: String
    }

    let project: String
    let name: String
    let folders: [String]
    let ancestors: [Ancestor]

    func validate(_ change: OmniTaskChange) throws {
        let row = change.after
        guard change.id == nil, change.before == nil, change.note == nil, change.completion == nil,
              change.reschedule == nil, change.rescheduleMode == nil, change.expectedModified == nil,
              row.projectID == project, SOPRun.validID(project), row.parentID == ancestors.first?.id,
              row.planned == nil, row.due == nil, row.tagIDs.isEmpty, !row.completed,
              row.recurrence == nil, row.estimatedMinutes == nil, row.flagged == nil,
              folders.count < PlanPolicy.maxDepth, folders.allSatisfy(TaskLinkPolicy.validID),
              Set(folders).count == folders.count, ancestors.count < PlanPolicy.maxDepth,
              Set(ancestors.map(\.id)).count == ancestors.count else { throw PlanPolicy.invalid }
        try PlanPolicy.check(name, "项目名称", limit: PlanPolicy.maxFacet)
        for parent in ancestors {
            guard SOPRun.validID(parent.id) else { throw PlanPolicy.invalid }
            try PlanPolicy.check(parent.title, SOPOutline.Policy.field, limit: PlanPolicy.maxTitle)
        }
    }
}

/// One explicitly confirmed node. Never schedule subsequent nodes or retry
/// uncertain requests. The shared write lease spans all journal transitions.
@MainActor
final class SOPDispatch {
    private typealias Policy = SOPJournal.Policy
    private let model: Workspace
    private let journal: SOPJournal
    private var state: SOPJournal.Snapshot
    private let preview: SOPPreview
    let target: SOPWriteGuard

    private init(_ state: SOPJournal.Snapshot, preview: SOPPreview, model: Workspace, target: SOPWriteGuard) {
        self.state = state
        self.preview = preview
        self.model = model
        self.target = target
        self.journal = SOPJournal(home: model.files.home)
    }

    private struct Destination {
        let guardData: SOPWriteGuard
        let parent: PlanItem?
        let title: String
    }

    private static func destination(_ run: SOPRun, preview: SOPPreview, model: Workspace,
                                    received: PlanItem? = nil, inspecting: Bool = false) throws -> Destination? {
        let nodes = try run.nodes(in: preview)
        let store = model.plans
        guard let catalog = store.catalog,
              let project = catalog.projects.first(where: { $0.id == run.project }),
              project.status == .active, project.repeating != true else { throw Policy.stale }
        let options = try SOPProjects(items: store.items, catalog: catalog, work: store.preferences.workScope,
                                      customer: preview.customer, inspecting: inspecting || received != nil)
        guard options.labels[run.project] != nil else { throw Policy.stale }
        let path = options.folders(of: project.id)
        guard path == preview.projects.folders(of: project.id) else { throw Policy.stale }
        let ids = Set(run.confirmed)
        var items = [String: PlanItem]()
        for item in store.items where item.origin == .omniFocus && !item.missing {
            if let id = item.remoteID, ids.contains(id) {
                guard items.updateValue(item, forKey: id) == nil else { throw Policy.stale }
            }
        }
        var verified = [Int: String]()
        func check(_ row: PlanItem, at index: Int) throws {
            guard let id = row.remoteID, row.origin == .omniFocus, !row.missing,
                  row.status == .todo, row.project?.id == run.project,
                  row.title.utf8.elementsEqual(nodes[index].title.utf8),
                  catalog.displayOnly?.contains(id) == false,
                  catalog.completionStates?[id]?.repeating != true,
                  ExistingTaskLink.isCurrent(id, catalog: catalog),
                  catalog.parents[id] == run.steps[index].parent.flatMap({ verified[$0] })
            else { throw Policy.stale }
        }
        for (index, id) in run.confirmed.enumerated() {
            guard let item = items[id], item.reviewIdentity == run.instances[index] else { throw Policy.stale }
            try check(item, at: index)
            verified[run.steps[index].position] = id
        }
        guard let step = run.next else {
            guard inspecting, received == nil, run.complete else { throw Policy.stale }
            return nil
        }
        if let received { try check(received, at: run.confirmed.count) }
        var ancestors = [SOPWriteGuard.Ancestor]()
        var cursor = step.parent.flatMap { verified[$0] }
        let parent = cursor.flatMap { items[$0] }
        guard step.parent == nil || parent != nil else { throw Policy.stale }
        while let id = cursor {
            guard ancestors.count < PlanPolicy.maxDepth, let row = items[id] else { throw Policy.stale }
            ancestors.append(.init(id: id, title: row.title))
            cursor = catalog.parents[id]
        }
        let guardData = SOPWriteGuard(project: project.id, name: project.name, folders: path, ancestors: ancestors)
        return Destination(guardData: guardData, parent: parent, title: nodes[run.confirmed.count].title)
    }

    static func inspect(_ run: SOPRun, preview: SOPPreview, model: Workspace, received: PlanItem? = nil) throws {
        try preview.check(model)
        _ = try destination(run, preview: preview, model: model, received: received, inspecting: true)
    }

    static func submit(_ state: SOPJournal.Snapshot, preview: SOPPreview, model: Workspace,
                       writer: OmniTaskWriter, reader: OmniPlanReader) async throws -> SOPJournal.Snapshot {
        guard let run = state.run, run.pending == nil, !run.complete else { throw Policy.unresolved }
        try await preview.recheck(model)
        guard let destination = try destination(run, preview: preview, model: model) else { throw Policy.stale }
        let store = model.plans
        let action = destination.parent.map(OmniEditTarget.child) ?? .create(project: run.project)
        var draft = try OmniEditDraft(target: action, catalog: store.catalog, items: store.items,
                                      version: preview.version, work: store.preferences.workScope.resolve(catalog: store.catalog))
        draft.values.title = destination.title
        let operation = SOPDispatch(state, preview: preview, model: model, target: destination.guardData)
        let result = try await model.omniWrites.apply(draft, store: store, sync: model.omniRefresh,
                                                      preferences: { model.extensions }, writer: writer, reader: reader,
                                                      links: model.verifiedOmniLinks, sop: operation)
        guard case .saved = result else { throw Policy.unresolved }
        return operation.state
    }

    func reserve() throws {
        state = try journal.reserve(state, preview: preview, model: model)
    }

    func reject(_ proof: TaskNotCreated) throws {
        state = try journal.rejected(state, proof: proof)
    }

    func record(_ id: String) throws {
        state = try journal.record(id, for: state)
    }

    /// Verify the entire created prefix before merging a full database read.
    /// A matching receipt alone cannot identify the intended database.
    func validateReadback(_ snapshot: OmniSnapshot) throws {
        guard let run = state.run, let receipt = run.pending?.receipt, !run.complete else { throw Policy.stale }
        let catalog = snapshot.catalog
        guard let project = catalog.projects.first(where: { $0.id == target.project }),
              project.status == .active, project.repeating != true,
              project.name.utf8.elementsEqual(target.name.utf8) else { throw Policy.stale }
        var folder = project.folderID
        var directory = [String: OmniCatalog.Folder]()
        for row in catalog.folders {
            guard directory.updateValue(row, forKey: row.id) == nil else { throw Policy.stale }
        }
        for id in target.folders {
            guard folder == id, let row = directory[id] else { throw Policy.stale }
            folder = row.parentID
        }
        guard folder == nil else { throw Policy.stale }
        let nodes = try run.nodes(in: preview)
        let prefix = run.confirmed + [receipt]
        let expected = Set(prefix)
        var rows = [String: OmniPlanRecord]()
        for row in snapshot.items where expected.contains(row.id) {
            guard rows.updateValue(row, forKey: row.id) == nil else { throw Policy.stale }
        }
        var verified = [Int: String]()
        for (index, id) in prefix.enumerated() {
            guard let row = rows[id], row.project?.id == run.project, row.status == .open,
                  row.title.utf8.elementsEqual(nodes[index].title.utf8),
                  catalog.displayOnly?.contains(id) == false, catalog.completionStates?[id]?.repeating != true,
                  ExistingTaskLink.isCurrent(id, catalog: catalog),
                  catalog.parents[id] == run.steps[index].parent.flatMap({ verified[$0] }) else { throw Policy.stale }
            if id == receipt {
                guard row.tags.isEmpty, row.planned == nil, row.due == nil else { throw Policy.stale }
            }
            verified[run.steps[index].position] = id
        }
    }

    func confirm(_ item: PlanItem) throws {
        try Task.checkCancellation()
        try preview.source.check(model)
        try model.plans.checkRevision(model.plans.generation)
        guard model.companionEnabled, preview.permit.current, let run = state.run,
              let id = item.remoteID, id == run.pending?.receipt,
              try Self.destination(run, preview: preview, model: model, received: item)?.guardData == target
        else { throw Policy.stale }
        state = try journal.confirm(id, instance: item.reviewIdentity, for: state)
        PlanArchivePolicy.log.info("SOP step confirmed after full read-back")
    }
}
