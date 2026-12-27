import Foundation
import IsleCore
import OSLog

/// Read only access-related fields. Selection and appearance changes should
/// not invalidate the sheet, but a second process may have removed a mount.
private struct MaterialReviewAccess: LocalArchivePolicy, Decodable {
    static let file = Desktop.settings.lastPathComponent
    static let maxBytes = Desktop.maxSettings
    static let stale = Problem("知识库授权或扩展设置已变化，请重新加载知识库后再核对。")
    static let unavailable = stale
    let mounts: [Mount]
    let extensions: ExtensionPreferences?
}

struct MaterialReviewStamp: Equatable, Sendable {
    let version: UUID
    let revisions: [CustomerWorkbenchDocuments.Revision]
    let blocked: Set<UUID>
    let customer: OmniCustomerScope?
    let enabled: Bool
    let ready: Bool
    private let preferences: ExtensionPreferences

    @MainActor init(_ model: Workspace, customer: OmniCustomerScope?) {
        self.customer = customer
        version = model.plans.generation
        revisions = model.shelves.map(CustomerWorkbenchDocuments.Revision.init)
        blocked = Set(model.markdownNotices.keys)
        enabled = model.companionEnabled
        preferences = model.extensions
        ready = model.plans.issue == nil && !model.inProgress && !model.omniWrites.busy &&
            (!enabled || (model.omniRefresh.reading == nil && !model.omniRefresh.requiresRefresh))
    }

    func checkAccess(_ files: WorkspaceFiles) throws {
        typealias Access = MaterialReviewAccess
        let data = try LocalArchiveFile<Access>(home: files.home).read()
        let saved = try data.map { try JSONDecoder().decode(Access.self, from: $0) }
        let mounts = saved?.mounts ?? []
        guard mounts.count <= Desktop.maxMounts, Set(mounts.map(\.id)).count == mounts.count,
              !enabled || saved?.extensions?.sameOmniSettings(as: preferences) == true
        else { throw Access.stale }
        for revision in revisions {
            let mount = revision.mount
            switch mount.mode {
            case .local:
                guard mount.path.utf8.elementsEqual(files.myLibrary.path.utf8) else { throw Access.stale }
            case .readOnly, .editor:
                guard mounts.contains(where: { $0 == mount && $0.path.utf8.elementsEqual(mount.path.utf8) })
                else { throw Access.stale }
            case .example: continue
            }
        }
    }

    @MainActor func monitorAccess(_ files: WorkspaceFiles) async throws {
        try await LocalArchiveFile<MaterialReviewAccess>.monitor(home: files.home, allowMissing: true) {
            try checkAccess(files)
        }
    }
}

struct MaterialReviewPage: Sendable {
    typealias Link = MaterialReviewIndex.Link
    typealias Rule = MaterialReviewPolicy
    enum State: String, Sendable {
        case changed = "有更新", current = "已核对", untracked = "未跟踪", unavailable = "暂不可用", limited = "超出核对上限"
    }
    struct Row: Identifiable, Sendable {
        let id: Link
        let state: State
        let baseline: MaterialReviewJournal.Record?
        let version: MaterialVersion?
    }

    let index: MaterialReviewIndex
    let journal: MaterialReviewJournal
    let rows: [Row]
    let changed: [Row]
    let affected: Set<UUID>

    init(index: MaterialReviewIndex, journal: MaterialReviewJournal, limit: Int = Rule.batchBytes) throws {
        self.index = index
        self.journal = journal
        var remaining = min(limit, Rule.batchBytes)
        var versions = [EntryKey: MaterialVersion]()
        var limited = Set<EntryKey>()
        var affected = Set<UUID>(), projects = Set<String>()
        var rows = [Row](), changed = [Row]()
        for link in index.links {
            try Task.checkCancellation()
            guard let entry = index.entries[link.key] else {
                rows.append(Row(id: link, state: .unavailable, baseline: nil, version: nil))
                continue
            }
            guard journal.count > 0, let record = try journal.record(MaterialReviewJournal.key(link, entry), mode: entry.mode)
            else {
                rows.append(Row(id: link, state: .untracked, baseline: nil, version: nil))
                continue
            }
            if versions[link.key] == nil && !limited.contains(link.key) {
                do { versions[link.key] = try MaterialVersion(entry, remaining: &remaining) }
                catch is Problem { limited.insert(link.key) }
            }
            guard let version = versions[link.key] else {
                rows.append(Row(id: link, state: .limited, baseline: record, version: nil))
                continue
            }
            let old = record.version
            let state: State = old.title == version.title && old.body == version.body &&
                old.sources == version.sources ? .current : .changed
            let row = Row(id: link, state: state, baseline: record, version: version)
            rows.append(row)
            guard state == .changed else { continue }
            changed.append(row)
            switch link.owner {
            case .task(let id, _): affected.insert(id)
            case .project(let id): projects.insert(id)
            }
        }
        for id in projects { affected.formUnion(index.members[id] ?? []) }
        self.rows = rows
        self.changed = changed
        self.affected = affected
    }

    static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let job = Task.detached(priority: .utility, operation: work)
        return try await withTaskCancellationHandler {
            let value = try await job.value
            try Task.checkCancellation()
            return value
        } onCancel: { job.cancel() }
    }
}

struct MaterialReviewSession: Sendable {
    typealias Rule = MaterialReviewPolicy
    let id = UUID()
    let stamp: MaterialReviewStamp
    let permit: OmniAutomation.Permit
    let linksDigest: Data?
    let page: MaterialReviewPage

    @MainActor private func checkWindow(_ model: Workspace) throws {
        try Task.checkCancellation()
        guard stamp.ready, stamp == MaterialReviewStamp(model, customer: stamp.customer),
              !stamp.enabled || (permit.current && linksDigest == model.taskLinks.reportDigest)
        else { throw Rule.stale }
    }

    @MainActor func check(_ model: Workspace) throws {
        try checkWindow(model)
        try stamp.checkAccess(model.files)
        try model.plans.checkRevision(stamp.version)
        if stamp.enabled { try model.taskLinks.checkRevision() }
        try page.journal.check(home: model.files.home)
    }

    @MainActor static func load(_ model: Workspace, stamp: MaterialReviewStamp,
                                hintOnly: Bool = false, excluding: Set<EntryKey> = []) async throws -> Self? {
        guard stamp.ready, stamp == MaterialReviewStamp(model, customer: stamp.customer) else { throw Rule.stale }
        let store = model.plans, files = model.files, permit = model.omniRefresh.permit
        let items = store.items, directory = store.catalog, preferences = store.preferences
        let documents = store.projectDocuments, shelves = model.shelves
        let links = stamp.enabled ? model.taskLinks.items : []
        let linksDigest = stamp.enabled ? model.taskLinks.reportDigest : nil
        let checkPlans = store.reviewRevisionCheck()
        let checkLinks = stamp.enabled ? model.taskLinks.reviewRevisionCheck() : nil
        let page = try await MaterialReviewPage.background { () throws -> MaterialReviewPage? in
            let journal = try MaterialReviewJournal(home: files.home)
            if hintOnly && journal.count == 0 { return nil }
            try stamp.checkAccess(files)
            if stamp.enabled {
                var projected = items
                ExistingTaskLink.project(links, onto: &projected)
                guard projected == items else { throw TaskLinkArchivePolicy.stale }
            }
            let index = try MaterialReviewIndex(items: items, catalog: directory, preferences: preferences,
                documents: documents, customer: stamp.customer, enabled: stamp.enabled, shelves: shelves,
                blocked: stamp.blocked, excluding: excluding)
            let page = try MaterialReviewPage(index: index, journal: journal)
            try Task.checkCancellation()
            try checkPlans()
            try checkLinks?()
            try journal.check(home: files.home)
            try stamp.checkAccess(files)
            return page
        }
        guard let page else { return nil }
        let session = Self(stamp: stamp, permit: permit, linksDigest: linksDigest, page: page)
        try session.checkWindow(model)
        Policy.logger.info("Material review completed, changed links \(page.changed.count, privacy: .public)")
        return session
    }
}
