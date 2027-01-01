import Foundation
import IsleCore

enum QuickOpenGroup: String, CaseIterable, Sendable {
    case all = "全部", library = "知识库", tasks = "任务", projects = "项目"
    case views = "智能视图", commands = "命令"

    func includes(_ part: Self) -> Bool { self == .all || self == part }
}

enum QuickOpenCommand: String, CaseIterable, Sendable {
    case today = "今日清单", timeline = "今日时间轴", morning = "晨间规划", evening = "今日收尾"
    case calendar = "计划日历", board = "任务看板", quadrants = "四象限", gantt = "甘特图"

    var section: PlanCenter.Section {
        switch self {
        case .today: .today
        case .board: .taskBoard
        case .quadrants: .quadrants
        case .gantt: .gantt
        case .calendar, .timeline, .morning, .evening: .calendar
        }
    }

    var context: String {
        switch self {
        case .morning: PlannerLayout.morning
        case .evening: PlannerLayout.evening
        default: PlanPolicy.groupLabel
        }
    }
}

/// Plan actions are not QuickOpenTargets. A document picker can never accept a
/// planner ID or execute a command in place of attaching a library article.
struct QuickOpenPalette: Sendable {
    enum Target: Hashable, Sendable {
        case entry(QuickOpenTarget)
        case task(UUID, UUID)
        case project(PlanFacet, remote: Bool)
        case view(PlannerSmartView)
        case command(QuickOpenCommand)

        var symbol: String {
            switch self {
            case .entry(.document): "doc.text"
            case .entry(.folder): "folder"
            case .entry(.library): "books.vertical"
            case .task: "checkmark.circle"
            case .project: "folder.badge.gearshape"
            case .view: "line.3.horizontal.decrease.circle"
            case .command: "command"
            }
        }
    }

    struct Row: Identifiable, Sendable {
        let id: Target
        let name: String
        let location: String
        var tag: String?
        var pinned = false
        var recent = false
        var disambiguation: String?
    }

    let rows: [Row]
    let total: Int
    let version: UUID?
    let permit: UUID?
    var sourceDigest: Data?

    static func run(_ text: String, group: QuickOpenGroup, project: PlanFacet? = nil,
                    shelves: [Shelf], state: LocalState, indexes: [UUID: LibraryIndex] = [:],
                    plans: QuickOpenPlans? = nil) throws -> Self {
        try Task.checkCancellation()
        let query = try QuickOpenQuery(text)
        let books = group.includes(.library) && project == nil
            ? try QuickOpenSearch.run(text, shelves: shelves, state: state, indexes: indexes)
            : QuickOpenPage(rows: [], total: .zero)
        var ranking = QuickOpenRanking<Row>(omitted: books.total - books.rows.count)
        for row in books.rows {
            ranking.offer(Row(id: .entry(row.id), name: row.name, location: row.location, tag: row.tag,
                              pinned: row.pinned, recent: row.recent, disambiguation: row.disambiguation), score: row.score)
        }
        // Blank, unfiltered input still opens the most recent knowledge entry.
        if let plans, group != .all || !query.isEmpty {
            try plans.append(to: &ranking, query: query, group: group, project: project)
        }
        var rows = ranking.rows
        // Same-named tasks can be in the same project. Do not print host IDs,
        // file paths or private notes to disambiguate two rows.
        let duplicates = Dictionary(grouping: rows.indices) { [rows[$0].name, rows[$0].location] }
        for indices in duplicates.values where indices.count > 1 {
            for (offset, index) in indices.enumerated() where rows[index].disambiguation == nil {
                rows[index].disambiguation = "\(offset + 1)/\(indices.count)"
            }
        }
        return Self(rows: rows, total: ranking.total, version: plans?.version, permit: plans?.permit,
                    sourceDigest: plans?.snapshot?.digest)
    }
}

struct QuickOpenPlans: Sendable {
    let version: UUID
    let items: [PlanItem]
    let work: PlanWorkScope
    let catalog: OmniCatalog?
    let views: [PlannerSmartView]
    let permit: UUID?
    var snapshot: PlanStore.SearchSnapshot?

    static func projectVisible(_ project: OmniCatalog.Project) -> Bool {
        project.status != .done && project.status != .dropped
    }

    /// Apply the same history, completion and project restrictions as Today.
    /// Membership tests must stay constant time for the largest allowed catalog.
    struct Access {
        let work: PlanWorkScope.Resolution
        private let restrictions: WeekBaseline.Groups?
        private let remote: Set<String>

        init(work: PlanWorkScope, items: [PlanItem], catalog: OmniCatalog?) throws {
            guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
            self.work = try work.resolve(catalog: catalog)
            restrictions = catalog.map { WeekBaseline.Groups(items: items, catalog: $0) }
            remote = Set(catalog?.taskIDs ?? [])
        }

        func includes(_ item: PlanItem) -> Bool {
            guard !item.missing, item.status.countsAsWork, work.includes(item) else { return false }
            guard item.origin == .omniFocus else { return true }
            guard let restrictions, let id = item.remoteID, remote.contains(id) else { return false }
            return restrictions.includes(item) && restrictions.canInspect(item)
        }
    }

    func append(to ranking: inout QuickOpenRanking<QuickOpenPalette.Row>, query: QuickOpenQuery,
                group: QuickOpenGroup, project: PlanFacet?) throws {
        typealias Row = QuickOpenPalette.Row
        if project == nil, group.includes(.commands) {
            for command in QuickOpenCommand.allCases {
                guard let score = query.score(title: command.rawValue, context: command.context) else { continue }
                ranking.offer(Row(id: .command(command), name: command.rawValue,
                                  location: QuickOpenGroup.commands.rawValue), score: score)
            }
        }
        if project == nil, group.includes(.views) {
            for view in views {
                try Task.checkCancellation()
                guard view.source != .omniFocus || permit != nil, (try? view.validate()) != nil else { continue }
                let location = [QuickOpenGroup.views.rawValue, view.target.label, view.dateRule.label]
                    .joined(separator: PlanPolicy.separator)
                guard let score = query.score(title: view.name, context: location) else { continue }
                ranking.offer(Row(id: .view(view), name: view.name, location: location), score: score)
            }
        }

        guard group.includes(.tasks) || group.includes(.projects) else { return }
        let directory = permit == nil ? nil : catalog
        let access = try Access(work: work, items: items, catalog: directory)
        guard !access.work.unavailable else {
            if group != .all { throw PlanWorkScope.unavailable }
            return
        }
        let includeProjects = group.includes(.projects) && project == nil
        let facets = try directory?.projectFacets() ?? []
        let current = Dictionary(facets.map { ($0.id, $0) }, uniquingKeysWith: { existing, _ in existing })
        var locals = Set<String>()
        for item in items {
            try Task.checkCancellation()
            guard access.includes(item) else { continue }
            let local = item.origin != .omniFocus
            if let project, !local || item.project?.id != project.id { continue }
            let currentProject = item.project.flatMap { current[$0.id] } ?? item.project
            if includeProjects, local, let facet = currentProject, locals.insert(facet.id).inserted,
               let score = query.score(title: facet.name, context: facet.fullName) {
                ranking.offer(Row(id: .project(facet, remote: false), name: facet.name,
                                  location: QuickOpenGroup.projects.rawValue + PlanPolicy.separator + PlanOrigin.local.label),
                              score: score)
            }
            guard group.includes(.tasks) else { continue }
            let context = currentProject?.fullName ?? item.origin.label
            guard let score = query.score(title: item.title, context: context) else { continue }
            let labels = [item.origin.label, currentProject?.fullName, item.status.label].compactMap { $0 }
            ranking.offer(Row(id: .task(item.id, item.reviewIdentity), name: item.title,
                              location: labels.joined(separator: PlanPolicy.separator)), score: score)
        }
        if includeProjects, let directory {
            let visible = Set(directory.projects.filter(Self.projectVisible).map(\.id))
            for facet in facets {
                try Task.checkCancellation()
                guard visible.contains(facet.id), access.work.allowsProject(facet.id),
                      let score = query.score(title: facet.name, context: facet.fullName) else { continue }
                let location = [QuickOpenGroup.projects.rawValue, PlanOrigin.omniFocus.label] + facet.path.dropLast()
                ranking.offer(Row(id: .project(facet, remote: true), name: facet.name,
                                  location: location.joined(separator: PlanPolicy.separator)), score: score)
            }
        }
    }
}

/// Capture the installed plan after the query debounce. Opening a blank
/// palette, searching library tags or using the document picker bypasses it.
struct QuickOpenInput: Sendable {
    let version: UUID?
    let items: [PlanItem]
    let work: PlanWorkScope
    let catalog: OmniCatalog?
    let home: URL
    let permit: OmniAutomation.Permit?
    let unavailable: Bool
    let verify: (@Sendable () throws -> Void)?
    let cached: PlanStore.SearchSnapshot?

    @MainActor init(store: PlanStore?, model: Workspace, cached: PlanStore.SearchSnapshot? = nil) {
        version = store?.generation
        unavailable = store?.issue != nil
        items = store?.items ?? []
        work = store?.preferences.workScope ?? .init()
        home = store?.reportHome ?? model.files.home
        permit = model.omniEnabled && !model.omniRefresh.requiresRefresh ? model.omniRefresh.permit : nil
        catalog = permit == nil ? nil : store?.catalog
        verify = store?.reviewRevisionCheck()
        self.cached = cached
    }

    func resolved(in group: QuickOpenGroup) throws -> QuickOpenPlans? {
        try Task.checkCancellation()
        let snapshot: PlanStore.SearchSnapshot?
        do {
            guard !unavailable else { throw PlanArchivePolicy.unavailable }
            try verify?()
            snapshot = try version == nil ? PlanStore.SearchSnapshot.read(home: home, cached: cached) : nil
        } catch {
            try Task.checkCancellation()
            if group == .all { return nil }
            throw error
        }
        let views = group.includes(.views) ? PlannerSmartViewStore(home: home).load() : []
        var permission: UUID?
        if let permit, permit.current, (try? permit.checkSettings()) != nil, permit.current {
            permission = permit.identity
        }
        guard let revision = version ?? snapshot?.version else { throw PlanArchivePolicy.stale }
        return QuickOpenPlans(version: revision, items: snapshot?.items ?? items, work: snapshot?.work ?? work,
                              catalog: permission == nil ? nil : (snapshot?.catalog ?? catalog),
                              views: views, permit: permission, snapshot: snapshot)
    }
}
