import Foundation
import IsleCore
import OSLog

struct PlanQuadrantSection: Identifiable, Sendable {
    typealias Row = PlanQuadrantProjection.Row
    let id: String
    let title: String?
    let rows: [Row]
    private enum Hierarchy {
        static let rootDepth = Int.zero
        static let depthStep = 1
        static let projectPrefix = "project-"
        static let headingPrefix = "heading-"
    }

    let completed: Bool

    func visibleRows(folded: Set<UUID>) -> [Row] {
        guard !folded.isEmpty else { return rows }
        var visible = [Row]()
        visible.reserveCapacity(rows.count)
        var hiddenDepth: Int?
        for row in rows {
            if let limit = hiddenDepth {
                if row.depth > limit { continue }
                hiddenDepth = nil
            }
            visible.append(row)
            if folded.contains(row.id) { hiddenDepth = row.depth }
        }
        return visible
    }

    static func groups(_ rows: [Row], mode: PlanQuadrantGroupMode, labels: PlanProjectLabels,
                       unassigned: Bool, headings: ProjectHeadings? = nil,
                       sort: TaskBoardSortPreset = .manual, catalog: OmniCatalog? = nil) throws -> [Self] {
        func sorted(_ rows: [Row]) -> [Row] {
            guard sort != .manual else { return rows }
            return sort.ordered(rows) { row in
                sort.listKey(row.item, schedule: row.inheritedSchedule, due: row.effectiveDue,
                             catalog: catalog, labels: labels)
            }
        }
        // Sort the authorized rows of each section before restoring its
        // hierarchy. A new order never changes which tasks belong to a section.
        func make(id: String, title: String?, rows: [Row], completed: Bool) throws -> Self {
            try Task.checkCancellation()
            return Self(id: id, title: title, rows: try ordered(sorted(rows)), completed: completed)
        }
        var result = [Self]()
        var active = [Row](), refine = [Row](), done = [Row]()
        for row in rows {
            try Task.checkCancellation()
            if row.item.status == .done { done.append(row) }
            else if unassigned && row.parentOnly { refine.append(row) }
            else { active.append(row) }
        }
        if !refine.isEmpty { result.append(try make(id: "refine", title: "待细化", rows: refine, completed: false)) }
        if !active.isEmpty {
            switch mode {
            case .flat:
                result.append(try make(id: "list", title: nil, rows: active, completed: false))
            case .project:
                var order = [String](), buckets = [String: [Row]](), without = [Row]()
                for row in active {
                    guard let project = row.item.project else { without.append(row); continue }
                    if buckets[project.id] == nil { order.append(project.id) }
                    buckets[project.id, default: []].append(row)
                }
                if sort == .project {
                    // Only the project rule may change project order. Within
                    // a project the user's heading order remains authoritative.
                    order = sorted(order.compactMap { buckets[$0]?.first }).compactMap { $0.item.project?.id }
                }
                for id in order {
                    guard let group = buckets[id], let project = group.first?.item.project else { continue }
                    let label = labels.label(for: project)
                    let projectKey = Hierarchy.projectPrefix + id
                    guard let headings, !headings.headings(in: id).isEmpty else {
                        result.append(try make(id: projectKey, title: label, rows: group, completed: false))
                        continue
                    }
                    for part in headings.groups(group, in: id, item: \.item) {
                        let key = part.heading.map { Hierarchy.headingPrefix + $0.id.uuidString } ?? projectKey
                        let title = label + PlanPolicy.separator + (part.heading?.title ?? ProjectHeadings.unassignedTitle)
                        result.append(try make(id: key, title: title, rows: part.rows, completed: false))
                    }
                }
                if !without.isEmpty { result.append(try make(id: "none", title: "无项目", rows: without, completed: false)) }
            case .dueDate:
                let cal = PlanPolicy.calendar
                let buckets = Dictionary(grouping: active) { $0.effectiveDue.map(cal.startOfDay(for:)) }
                for day in buckets.keys.compactMap({ $0 }).sorted() {
                    try Task.checkCancellation()
                    if let group = buckets[day] {
                        let key = WeekPolicy.key(day)
                        result.append(try make(id: "due-" + key, title: key, rows: group, completed: false))
                    }
                }
                if let undated = buckets[nil] {
                    result.append(try make(id: "undated", title: "无截止日", rows: undated, completed: false))
                }
            }
        }
        if !done.isEmpty { result.append(try make(id: "done", title: "已完成", rows: done, completed: true)) }
        return result
    }

    private static func ordered(_ rows: [Row]) throws -> [Row] {
        guard !rows.isEmpty else { return [] }
        var ids = Set<UUID>(minimumCapacity: rows.count)
        for row in rows {
            try Task.checkCancellation()
            guard ids.insert(row.id).inserted else { throw PlanPolicy.invalid }
        }
        var roots = [Row](), children = [UUID: [Row]]()
        for row in rows {
            try Task.checkCancellation()
            if let parentID = row.parentID, ids.contains(parentID) {
                guard parentID != row.id else { throw PlanPolicy.invalid }
                children[parentID, default: []].append(row)
            } else {
                roots.append(row)
            }
        }
        var result = [Row]()
        result.reserveCapacity(rows.count)
        var visited = Set<UUID>(minimumCapacity: rows.count)
        var stack = [(row: Row, depth: Int)]()
        stack.reserveCapacity(rows.count)
        for root in roots.reversed() {
            stack.append((root, Hierarchy.rootDepth))
        }
        while let entry = stack.popLast() {
            try Task.checkCancellation()
            guard entry.depth <= PlanPolicy.maxDepth else { throw PlanPolicy.invalid }
            guard visited.insert(entry.row.id).inserted else { throw PlanPolicy.invalid }
            let kids = children[entry.row.id] ?? []
            var copy = entry.row
            copy.depth = entry.depth
            copy.hasChildren = !kids.isEmpty
            result.append(copy)
            if !kids.isEmpty {
                let nextDepth = entry.depth + Hierarchy.depthStep
                for child in kids.reversed() {
                    stack.append((child, nextDepth))
                }
            }
        }
        guard result.count == rows.count else { throw PlanPolicy.invalid }
        return result
    }
}

struct PlanQuadrantPage: Sendable {
    struct Input: Equatable, Sendable {
        let request: PlanRequest
        let config: PlanQuadrantConfig?
        let query: String
        let railQuery: String
        var pending = false
        var period: TaskBoardPeriod? = nil
        var sort: TaskBoardSortPreset = .manual
    }
    struct Card: Sendable {
        let sections: [PlanQuadrantSection]
        let count: Int

        init(_ rows: [PlanQuadrantProjection.Row], labels: PlanProjectLabels,
             mode: PlanQuadrantGroupMode, unassigned: Bool = false, headings: ProjectHeadings? = nil,
             sort: TaskBoardSortPreset = .manual, catalog: OmniCatalog? = nil) throws {
            sections = try PlanQuadrantSection.groups(rows, mode: mode, labels: labels,
                                                      unassigned: unassigned, headings: headings,
                                                      sort: sort, catalog: catalog)
            count = sections.reduce(.zero) { $0 + ($1.completed ? .zero : $1.rows.count) }
        }
    }
    let input: Input
    let directory: PlanQuadrantDirectory
    private let projection: PlanQuadrantProjection
    let cards: [PlanQuadrant: Card]
    let rail: Card
    let rows: [UUID: PlanItem]
    private let rowOffsets: [UUID: Int]
    let grades: [UUID: PlanQuadrant]
    let fallbacks: [UUID: PlanQuadrant]
    let completion: OmniCompletionAccess
    let protected: Set<String>
    let focus: Set<UUID>
    let week: Date
    let selectedLabel: String?
    let previewContext: PlanQuadrantRulePreviewContext
    var config: PlanQuadrantConfig { input.config ?? .init() }

    init(input: Input, items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
         dependencies: [PlanDependency], pending: Bool, previous: Self? = nil,
         derivedSnapshot: PlanDerivedSnapshot? = nil) throws {
        let request = input.request, filter = request.filter
        try PlanPolicy.checkInput(input.query, "搜索", limit: PlanPolicy.maxTitle)
        try PlanPolicy.checkInput(input.railQuery, "未分级搜索", limit: PlanPolicy.maxTitle)
        let config = input.config ?? .init()
        try config.validate()
        try input.period?.validate()
        // A rail search only changes the unassigned rows. Never reuse an index across
        // a generation, permission, work scope, time zone or customer change.
        let cached = previous.flatMap { $0.input.request == request && $0.input.pending == pending ? $0 : nil }
        let index = try cached?.directory ?? PlanQuadrantDirectory(items: items, preferences: preferences,
                                                                   catalog: catalog, filter: filter)
        let result: PlanQuadrantProjection
        let sameBuckets = cached?.input.config == input.config && cached?.input.query == input.query
            && cached?.input.period == input.period
        if let cached, sameBuckets {
            result = cached.projection
        } else {
            result = try PlanQuadrantProjection.build(items: items, preferences: preferences, filter: filter,
                catalog: catalog, dependencies: dependencies, config: config, query: input.query, today: request.today,
                omniEnabled: request.omniEnabled, projectDisplay: request.projectDisplay, period: input.period,
                derivedSnapshot: derivedSnapshot, generation: request.version)
        }
        projection = result
        self.input = input
        previewContext = PlanQuadrantRulePreviewContext(items: items, preferences: preferences, catalog: catalog,
            dependencies: dependencies, filter: filter, query: input.query, today: request.today,
            omniEnabled: request.omniEnabled, projectDisplay: request.projectDisplay, period: input.period)
        directory = index
        // A sort change can reuse the eligibility and grading projection.
        // Only cards with an identical display order may reuse their sections.
        let sameCards = sameBuckets && cached?.input.sort == input.sort
        let source = request.omniEnabled ? catalog : nil
        var display = [PlanQuadrant: Card](), lookup = [UUID: PlanItem](), graded = [UUID: PlanQuadrant]()
        var following = [UUID: PlanQuadrant]()
        var offsets = [UUID: Int]()
        for q in PlanQuadrant.allCases {
            let bucket = result.buckets[q] ?? []
            if sameCards, let card = cached?.cards[q] { display[q] = card }
            else {
                display[q] = try Card(bucket, labels: result.projectLabels, mode: config.groupMode,
                                      headings: preferences.projectHeadings, sort: input.sort, catalog: source)
            }
            for (offset, row) in bucket.enumerated() {
                offsets[row.id] = offset
                lookup[row.id] = row.item
                graded[row.id] = q
                if let fallback = row.fallback { following[row.id] = fallback }
            }
        }
        let text = input.railQuery.clean
        var ungraded = [PlanQuadrantProjection.Row]()
        for (offset, row) in result.unassigned.enumerated() {
            try Task.checkCancellation()
            guard text.isEmpty || row.item.title.localizedCaseInsensitiveContains(text) ||
                preferences.projectHeadings?.heading(for: row.item)?.title.localizedCaseInsensitiveContains(text) == true
            else { continue }
            ungraded.append(row)
            offsets[row.id] = offset
            lookup[row.id] = row.item
            if let fallback = row.fallback { following[row.id] = fallback }
        }
        rail = try Card(ungraded, labels: result.projectLabels, mode: config.groupMode, unassigned: true,
                        headings: preferences.projectHeadings, sort: input.sort, catalog: source)
        if input.sort != .manual {
            PlanArchivePolicy.log.debug("Quadrants sorted, rule=\(input.sort.rawValue, privacy: .public), rows=\(lookup.count, privacy: .public), reused=\(sameCards, privacy: .public)")
        }
        rowOffsets = offsets
        fallbacks = following
        rows = lookup
        grades = graded
        cards = display
        completion = cached?.completion ?? OmniCompletionAccess(enabled: request.omniEnabled, catalog: catalog,
                                           requiresRefresh: pending, items: items)
        protected = catalog?.displayOnly ?? []
        week = PlanPolicy.calendar.dateInterval(of: .weekOfYear, for: request.today)?.start ?? request.today
        focus = Set(preferences.weeklyFocus?[WeekPolicy.key(week)] ?? [])
        if filter.selected.isEmpty { selectedLabel = nil }
        else if preferences.group == .tag, filter.selected.count == OmniWritePolicy.one,
                let id = filter.selected.first, let tag = index.byID[id] {
            selectedLabel = "标签 · " + tag.fullName
        } else { selectedLabel = "\(preferences.group.label)筛选 · \(filter.selected.count)" }
    }

    /// Accept section rows after grouping. A separate priority, due date or
    /// completion state can put the direct parent in another visible section.
    func parentCaption(for row: PlanQuadrantProjection.Row) -> String? {
        guard row.depth == .zero, let parent = row.parentID else { return nil }
        return rows[parent]?.title
    }

    func parentCaption(for row: PlanQuadrantProjection.Row, source: PlanQuadrant?) -> String? {
        guard let context = parentContext(for: row) else { return parentCaption(for: row) }
        let path = context.path.joined(separator: " › ")
        guard !path.isEmpty else { return nil }
        if !context.isVisible { return "上级任务 · \(path)（当前筛选外）" }
        if let quadrant = context.quadrant, quadrant != source {
            return "上级任务 · \(path)（\(quadrant.numeral) 象限）"
        }
        return "上级任务 · \(path)"
    }

    /// Returns a safe breadcrumb for a visible child whose parent is hidden by
    /// the current display filter. The projection only creates this context for
    /// parents that passed the same source, customer, work-scope and validity
    /// checks as the child.
    func parentContext(for row: PlanQuadrantProjection.Row) -> PlanQuadrantProjection.ParentContext? {
        guard row.depth == .zero else { return nil }
        return row.parentContext
    }

    /// Offsets refer to the original projection, but only include visible rail matches.
    func row(for id: UUID) -> PlanQuadrantProjection.Row? {
        guard let offset = rowOffsets[id] else { return nil }
        let bucket = grades[id].flatMap { projection.buckets[$0] } ?? projection.unassigned
        guard bucket.indices.contains(offset), bucket[offset].id == id else { return nil }
        return bucket[offset]
    }

    func resolve(_ payload: PlanDragPayload, session: UUID, version: UUID) throws -> PlanItem {
        guard session == payload.sessionID, version == payload.storeGeneration,
              version == input.request.version, let item = rows[payload.taskID] else {
            throw PlanArchivePolicy.stale
        }
        return item
    }
}
