import Foundation
import IsleCore
import OSLog

/// Only the project and direct ancestry of this one insertion are sent.
struct SOPWriteGuard: Codable, Equatable, Sendable {
    struct Ancestor: Codable, Equatable, Sendable {
        let id: String
        let title: String
        var fields: SOPTaskAttributes? = nil
    }

    let project: String
    let name: String
    let folders: [String]
    let ancestors: [Ancestor]
    var attributes: SOPTaskAttributes? = nil

    func validate(_ change: OmniTaskChange) throws {
        let row = change.after
        guard change.id == nil, change.before == nil, change.note == nil, change.completion == nil,
              change.reschedule == nil, change.rescheduleMode == nil, change.expectedModified == nil,
              row.projectID == project, SOPRun.validID(project), row.parentID == ancestors.first?.id,
              !row.completed, row.recurrence == nil, change.execution == nil, change.reviewCreation == nil,
              folders.count < PlanPolicy.maxDepth, folders.allSatisfy(SOPRun.validID),
              Set(folders).count == folders.count, ancestors.count < PlanPolicy.maxDepth,
              Set(ancestors.map(\.id)).count == ancestors.count else { throw PlanPolicy.invalid }
        if let attributes {
            try attributes.validate()
            guard attributes.matches(row) else { throw PlanPolicy.invalid }
        } else {
            guard row.planned == nil, row.due == nil, row.tagIDs.isEmpty, row.estimatedMinutes == nil,
                  row.flagged == nil else { throw PlanPolicy.invalid }
        }
        try PlanPolicy.check(name, "项目名称", limit: PlanPolicy.maxFacet)
        for parent in ancestors {
            guard SOPRun.validID(parent.id) else { throw PlanPolicy.invalid }
            try PlanPolicy.check(parent.title, SOPOutline.Policy.field, limit: PlanPolicy.maxTitle)
            if let fields = parent.fields {
                try fields.validate()
                guard fields.title.utf8.elementsEqual(parent.title.utf8) else { throw PlanPolicy.invalid }
            }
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
    private let access: SOPAccess
    let target: SOPWriteGuard

    private init(_ state: SOPJournal.Snapshot, preview: SOPPreview, model: Workspace, target: SOPWriteGuard) {
        self.state = state
        self.preview = preview
        self.access = SOPAccess(model, customer: preview.customer)
        self.model = model
        self.target = target
        self.journal = SOPJournal(home: model.files.home)
    }

    private struct Destination {
        let guardData: SOPWriteGuard
        let parent: PlanItem?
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
        var resolver = SOPTaskAttributes.Resolver(catalog: catalog, zone: .current,
                                                  indexTasks: !ids.isEmpty || received != nil)
        var items = [String: PlanItem]()
        if !ids.isEmpty {
            for item in store.items where item.origin == .omniFocus && !item.missing {
                if let id = item.remoteID, ids.contains(id) {
                    guard items.updateValue(item, forKey: id) == nil else { throw Policy.stale }
                }
            }
        }
        var verified = [Int: String]()
        var checked = [String: SOPTaskAttributes]()
        func check(_ row: PlanItem, at index: Int, fields: SOPTaskAttributes) throws {
            guard let id = row.remoteID, row.origin == .omniFocus, !row.missing,
                  row.status == .todo, row.project?.id == run.project,
                  fields.matches(row, resolver: resolver),
                  catalog.displayOnly?.contains(id) == false,
                  catalog.completionStates?[id]?.repeating != true,
                  ExistingTaskLink.isCurrent(id, catalog: catalog),
                  catalog.parents[id] == run.steps[index].parent.flatMap({ verified[$0] })
            else { throw Policy.stale }
        }
        for (index, id) in run.confirmed.enumerated() {
            guard let item = items[id], item.reviewIdentity == run.instances[index] else { throw Policy.stale }
            let fields = try run.checkedFields(nodes[index], index: index, resolver: &resolver)
            try check(item, at: index, fields: fields)
            checked[id] = fields
            verified[run.steps[index].position] = id
        }
        guard let step = run.next else {
            guard inspecting, received == nil, run.complete else { throw Policy.stale }
            return nil
        }
        let attributes = try run.checkedFields(nodes[run.confirmed.count], index: run.confirmed.count, resolver: &resolver)
        if let received { try check(received, at: run.confirmed.count, fields: attributes) }
        var ancestors = [SOPWriteGuard.Ancestor]()
        var cursor = step.parent.flatMap { verified[$0] }
        let parent = cursor.flatMap { items[$0] }
        guard step.parent == nil || parent != nil else { throw Policy.stale }
        while let id = cursor {
            guard ancestors.count < PlanPolicy.maxDepth, let row = items[id], let fields = checked[id] else { throw Policy.stale }
            ancestors.append(.init(id: id, title: row.title, fields: fields))
            cursor = catalog.parents[id]
        }
        let guardData = SOPWriteGuard(project: project.id, name: project.name, folders: path,
                                      ancestors: ancestors, attributes: attributes)
        return Destination(guardData: guardData, parent: parent)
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
        guard let attributes = destination.guardData.attributes else { throw Policy.stale }
        attributes.apply(to: &draft.values)
        let operation = SOPDispatch(state, preview: preview, model: model, target: destination.guardData)
        // Both the mutation and the subsequent read can wait behind another
        // automation job. Check at the front of the queue before either call.
        let checkPlan = store.reviewRevisionCheck(), home = model.files.home
        let result = try await OmniAutomation.checkingBeforeDispatch({ [access = operation.access] in
            try access.check()
            try preview.source.verifyDisk(home: home)
            try checkPlan()
            try access.check()
        }) {
            try await model.omniWrites.apply(draft, store: store, sync: model.omniRefresh,
                                             preferences: { model.extensions }, writer: writer, reader: reader,
                                             links: model.verifiedOmniLinks, sop: operation)
        }
        guard case .saved = result else { throw Policy.unresolved }
        return operation.state
    }

    func reserve() throws {
        state = try journal.reserve(state, preview: preview, model: model)
    }

    func reservationCheck() -> @Sendable () throws -> Void {
        let reserved = state
        return { [journal] in try journal.checkCurrent(reserved) }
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
        try access.check()
        try preview.source.check(model)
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
        var resolver = SOPTaskAttributes.Resolver(catalog: catalog, zone: .current)
        var rows = [String: OmniPlanRecord]()
        for row in snapshot.items where expected.contains(row.id) {
            guard rows.updateValue(row, forKey: row.id) == nil else { throw Policy.stale }
        }
        var verified = [Int: String]()
        for (index, id) in prefix.enumerated() {
            let fields = try run.checkedFields(nodes[index], index: index, resolver: &resolver)
            guard let row = rows[id], row.project?.id == run.project, row.status == .open,
                  fields.matches(row, resolver: resolver),
                  catalog.displayOnly?.contains(id) == false, catalog.completionStates?[id]?.repeating != true,
                  ExistingTaskLink.isCurrent(id, catalog: catalog),
                  catalog.parents[id] == run.steps[index].parent.flatMap({ verified[$0] }) else { throw Policy.stale }
            verified[run.steps[index].position] = id
        }
    }

    func confirm(_ item: PlanItem) throws {
        try Task.checkCancellation()
        try access.check()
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
