import Foundation
import IsleCore
import OSLog

/// One visible folder, including its empty projects. Progress comes from the
/// outline's regular leaves. The two task lists also include parents and extras.
struct CustomerWorkbench: Identifiable, Sendable {
    enum Section: String, CaseIterable, Sendable {
        case pending = "待办任务", deliveries = "交付成果", thisWeek = "本周交付"
    }

    struct Project: Identifiable, Sendable {
        let id: String
        fileprivate(set) var path: String
        fileprivate(set) var relativePath: String
        let total: Int
        let finished: Int
        fileprivate(set) var pending = Int.zero
        fileprivate(set) var delivered = Int.zero
    }

    private enum Labels {
        static let query = "客户工作台搜索词"
    }

    private typealias Row = OmniProjectIndex.Row
    let id: UUID
    let folderID: String
    let sources: CustomerSources
    let projects: [Project]
    let pending: [OmniProjectIndex.Row]
    let deliveries: [OmniProjectIndex.Row]
    let hierarchy: PlannerListHierarchy
    let thisWeek: Int
    let overdue: Int
    let today: Int
    let nextRefresh: Date
    private let positions: [String: Int]

    init(index: OmniProjectIndex, folderID: String, now: Date) throws {
        self = try Self.load(index: index, folderID: folderID, now: now).board
    }

    /// The default task pane and the workbench share one complete folder read.
    /// Never accept a caller's date-filtered or folded page as a summary input.
    static func load(index: OmniProjectIndex, folderID: String, now: Date) throws
        -> (page: OmniProjectIndex.Page, board: CustomerWorkbench) {
        try Task.checkCancellation()
        guard TaskLinkPolicy.validID(folderID) else { throw PlanPolicy.invalid }
        let page = try index.page(selection: .folder(folderID), scope: .all, collapsed: [], now: now)
        return (page, try Self(page: page, folderID: folderID, now: now))
    }

    private init(page: OmniProjectIndex.Page, folderID: String, now: Date) throws {
        guard let progress = page.progress else { throw PlanArchivePolicy.stale }
        guard progress.count <= OmniCatalog.maxProjects, page.rows.count <= PlanPolicy.maxItems else {
            throw PlanArchivePolicy.full
        }
        let week = PlanFilter(scope: .week, focus: now).interval
        guard week.start <= now, now < week.end else { throw PlanPolicy.invalid }

        // Use live project IDs even when a local task still carries an old path.
        var positions = [String: Int](), paths = [String: [String]](), projects = [Project]()
        for offset in progress.indices {
            try Task.checkCancellation()
            let entry = progress[offset]
            let path = entry.node.path
            paths[path, default: []].append(entry.id)
            positions[entry.id] = projects.count
            let relative = try page.relativePath(forProjectAt: offset)
            projects.append(Project(id: entry.id, path: path, relativePath: relative,
                                    total: entry.total, finished: entry.finished))
        }
        for (id, suffix) in try PlanProjectLabels.distinguish(paths) {
            try Task.checkCancellation()
            guard let offset = positions[id] else { throw PlanArchivePolicy.invalidSync }
            projects[offset].path += suffix
            projects[offset].relativePath += suffix
        }

        var pending = [Row](), deliveries = [Row]()
        var thisWeek = Int.zero, refresh = page.nextRefresh
        for row in page.rows {
            try Task.checkCancellation()
            guard let id = row.item.project?.id, let offset = positions[id] else {
                throw PlanArchivePolicy.invalidSync
            }
            switch row.item.status {
            case .todo, .doing:
                pending.append(row)
                projects[offset].pending += 1
            case .done:
                guard let at = row.item.completed else { continue }
                guard at <= now else {
                    refresh = min(refresh, at)
                    continue
                }
                deliveries.append(row)
                projects[offset].delivered += 1
                if at >= week.start { thisWeek += 1 }
            case .cancelled: continue
            }
        }
        try pending.sort { lhs, rhs in
            try Task.checkCancellation()
            if lhs.todayGroup != nil || rhs.todayGroup != nil {
                guard lhs.todayGroup != nil, rhs.todayGroup != nil else { return lhs.todayGroup != nil }
                return Row.pendingOrder(lhs, rhs)
            }
            // Outside today's groups use the effective plan, then the deadline
            // for tasks without a plan. Equal timestamps keep outline order.
            return Self.orderDate(lhs) < Self.orderDate(rhs)
        }
        try deliveries.sort { lhs, rhs in
            try Task.checkCancellation()
            return (lhs.item.completed ?? .distantPast) > (rhs.item.completed ?? .distantPast)
        }
        try Task.checkCancellation()
        self.id = UUID()
        self.folderID = folderID
        self.sources = page.sources
        self.positions = positions
        self.projects = projects
        self.pending = pending
        self.deliveries = deliveries
        self.hierarchy = page.hierarchy
        self.thisWeek = thisWeek
        self.overdue = page.counts[.overdue, default: .zero]
        self.today = page.counts[.pending, default: .zero]
        self.nextRefresh = refresh
        PlanArchivePolicy.log.debug("Customer workbench prepared, projects=\(projects.count), pending=\(pending.count), deliveries=\(deliveries.count), week=\(thisWeek)")
    }

    private static func orderDate(_ row: Row) -> Date {
        row.schedule?.time ?? row.schedule?.day ?? row.item.due ?? .distantFuture
    }

    func path(for row: OmniProjectIndex.Row) -> String {
        guard let id = row.item.project?.id, let offset = positions[id] else { return PlanGroup.project.unassigned }
        return projects[offset].path
    }

    private static func searchTerm(_ query: String) throws -> String {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, Labels.query, limit: PlannerLayout.filterLimit)
        return query.clean
    }

    func matchingProjects(query: String) throws -> [Project] {
        let term = try Self.searchTerm(query)
        guard !term.isEmpty else { return projects }
        return try projects.filter { project in
            try Task.checkCancellation()
            return project.path.localizedCaseInsensitiveContains(term)
        }
    }

    func results(_ section: Section, query: String) throws -> [OmniProjectIndex.Row] {
        let term = try Self.searchTerm(query)
        let rows: ArraySlice<Row>
        switch section {
        case .pending:
            if term.isEmpty { return pending }
            rows = pending[...]
        case .deliveries:
            if term.isEmpty { return deliveries }
            rows = deliveries[...]
        // Newest first and no future completions, so the week is a prefix.
        case .thisWeek:
            rows = deliveries.prefix(thisWeek)
            if term.isEmpty { return Array(rows) }
        }

        // Match each current path at most once, even in large single-project folders.
        var matches = [String: Bool]()
        return try rows.filter { row in
            try Task.checkCancellation()
            if row.item.title.localizedCaseInsensitiveContains(term) { return true }
            guard let id = row.item.project?.id else { return false }
            if let match = matches[id] { return match }
            let match = path(for: row).localizedCaseInsensitiveContains(term)
            matches[id] = match
            return match
        }
    }
}
