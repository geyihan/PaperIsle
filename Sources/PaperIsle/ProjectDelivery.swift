import Foundation
import IsleCore

/// Frozen source data. Construct the index outside the main actor.
struct DeliveryInput: Sendable {
    let context: ReportContext
    let version: UUID
    let source: ReportSourceStamp
    let opened: Date
    let synced: Date
    private let items: [PlanItem]
    private let catalog: OmniCatalog
    private let work: PlanWorkScope
    private let documents: [EntryKey]
    private let shelves: [Shelf]

    @MainActor init(store: PlanStore, shelves: [Shelf], context: ReportContext, now: Date = .now) throws {
        try context.validate()
        try PlanPolicy.validateDate(now)
        guard context.kind == .project, let id = context.filter.projectID,
              context.date <= now, context.zone == TimeZone.current.identifier,
              let catalog = store.catalog, let sync = store.lastSync else { throw ReportPolicy.stale }
        try store.checkRevision(store.generation)
        try store.taskLinks.checkRevision()
        self.context = context
        version = store.generation
        let direct = store.projectDocuments[id] ?? []
        var relevant = Set(direct.map(\.library))
        for item in store.items where item.project?.id == id && context.filter.sources.includes(item.origin) &&
            !item.missing && item.status != .cancelled {
            relevant.formUnion(item.documentKeys.map(\.library))
        }
        source = ReportSourceStamp.capture(store: store, shelves: shelves).restricted(to: relevant)
        opened = now
        synced = sync
        self.catalog = catalog
        items = store.items
        work = store.preferences.workScope
        documents = direct
        self.shelves = shelves
    }

    func load() throws -> ProjectDelivery {
        try ProjectDelivery(context: context, catalog: catalog, items: items, work: work,
                            documents: documents, shelves: shelves, now: opened)
    }
}

struct ProjectDelivery: Sendable {
    struct Record: Identifiable, Sendable {
        let id: UUID
        let title: String
        let origin: PlanOrigin
        let planned: Date?
        let completed: Date?
        let done: Bool
        let overdue: Bool
        let milestone: Bool
        let extra: Bool
        let actual: Int?
        let estimate: Int?
        let changes: Int
        let materials: [EntryKey]
    }

    struct Material: Identifiable, Sendable {
        let id: EntryKey
        let title: String?
        let project: Bool
        let library: String?
        let firstTask: String?
        let linkedTasks: Int
    }

    let name: String
    let records: [Record]
    let materials: [Material]
    let totals: DeliveryTotals
    let missing: Int
    let cancelled: Int
    let parents: Int

    init(context: ReportContext, catalog: OmniCatalog, items: [PlanItem], work: PlanWorkScope = .init(),
         documents: [EntryKey] = [], shelves: [Shelf] = [], now: Date) throws {
        try context.validate()
        try PlanPolicy.validateDate(now)
        let filter = context.filter
        guard context.kind == .project, let id = filter.projectID, context.date <= now,
              context.zone == TimeZone.current.identifier, items.count <= PlanPolicy.maxItems,
              documents.count <= PlanArchivePolicy.maxProjectDocuments, Set(documents).count == documents.count,
              let project = catalog.projects.first(where: { $0.id == id }) else { throw PlanArchivePolicy.stale }
        let index = try OmniProjectIndex(catalog: catalog, items: items, sources: filter.sources, workScope: work)
        let page = try index.page(selection: .project(id), scope: .all, collapsed: [], now: now,
                                  projectFolderID: filter.folderID)
        guard page.projectIDs == [id], page.sources == filter.sources else { throw PlanArchivePolicy.stale }
        name = project.name
        cancelled = page.counts[.cancelled, default: .zero]
        missing = items.filter { $0.missing && $0.project?.id == id && filter.sources.includes($0.origin) }.count
        var selected = [PlanItem]()
        var identities = Set<UUID>()
        var records = [Record]()
        var keys = documents
        let direct = Set(documents)
        var links = [EntryKey: Int]()
        var firstTask = [EntryKey: String]()
        for row in page.rows {
            try Task.checkCancellation()
            let item = row.item
            guard item.project?.id == id, identities.insert(item.reviewIdentity).inserted else {
                throw PlanArchivePolicy.invalidSync
            }
            for key in item.documentKeys {
                if links[key] == nil && !direct.contains(key) { keys.append(key) }
                if firstTask[key] == nil { firstTask[key] = item.title }
                links[key, default: .zero] += 1
            }
            guard !row.hasChildren else { continue }
            selected.append(item)
            let done = item.status == .done
            records.append(Record(id: item.reviewIdentity, title: item.title, origin: item.origin,
                                  planned: done ? item.planned : row.schedule?.day,
                                  completed: item.completed.flatMap { $0 <= now ? $0 : nil },
                                  done: done, overdue: !done && item.due.map { $0 < now } == true,
                                  milestone: item.milestone == true, extra: item.extra,
                                  actual: item.actualMinutes, estimate: item.estimatedMinutes,
                                  changes: item.moves.count, materials: item.documentKeys))
        }
        parents = page.rows.count - records.count
        self.records = records
        totals = try DeliveryTotals(items: selected, now: now)
        let references = try ReportMaterials.references(keys: Set(keys), shelves: shelves)
        var names = [UUID: String]()
        for shelf in shelves {
            guard names.updateValue(shelf.library.name, forKey: shelf.id) == nil else { throw ReportPolicy.invalid }
        }
        materials = keys.map { Material(id: $0, title: references[$0]?.title, project: direct.contains($0),
                                         library: names[$0.library], firstTask: firstTask[$0],
                                         linkedTasks: links[$0, default: .zero]) }
        ReportPolicy.log.info("Built project report, rows=\(records.count, privacy: .public), references=\(keys.count, privacy: .public)")
    }
}
