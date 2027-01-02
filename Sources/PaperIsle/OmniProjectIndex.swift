import Foundation
import IsleCore

/// The two outlines are flattened in source order once. Every directory node owns
/// a contiguous range in both the project list and the task outline, including
/// empty ranges. Raw names never participate in identity or aggregation.
struct OmniProjectIndex: Sendable {
    enum Key: Hashable, Sendable {
        case inbox
        case folder(String)
        case project(String)
    }

    enum Scope: String, CaseIterable, Sendable {
        case all = "全部", today = "今日待办", completed = "今日完成", week = "本周计划"
        case cancelled = "已取消"
        case pending = "文件夹今日待办", overdue = "已逾期"

        /// Keep the original plan-day-only filter on projects and the inbox.
        static let standard: [Self] = [.all, .today, .completed, .week, .cancelled]
        static let folder: [Self] = [.all, .pending, .overdue, .week, .completed, .cancelled]
        var label: String { self == .pending ? Self.today.rawValue : rawValue }
    }

    struct Node: Identifiable, Sendable {
        let id: Key
        let name: String
        fileprivate let ancestors: [String]
        let hasChildren: Bool
        fileprivate(set) var count: Int
        fileprivate var localCount = Int.zero

        var depth: Int { ancestors.count }
        var path: String { (ancestors + [name]).joined(separator: PlanPolicy.separator) }
    }

    struct Row: Identifiable, Sendable {
        var id: UUID { item.id }
        let item: PlanItem
        let schedule: OmniPlanSchedule?
        /// A local record may retain an older path. Never feed a rewritten
        /// PlanItem to the editor or compare-and-replace guard.
        fileprivate let currentProject: String?
        var projectPath: String? { currentProject ?? item.project?.fullName }
        fileprivate(set) var depth: Int
        fileprivate(set) var hasChildren: Bool
        let editable: Bool
        let canAddChild: Bool
        fileprivate(set) var todayGroup: OmniTodayIndex.Group?
        fileprivate var countsTowardProgress: Bool { item.status.countsAsWork && !hasChildren && !item.extra }

        // A completed task keeps its own historical plan even if its parent moves.
        fileprivate var plannedDay: Date? { item.status == .done ? item.planned : schedule?.day }

        fileprivate static func earlier(_ lhs: Row, _ rhs: Row) -> Bool {
            let left = lhs.plannedDay ?? .distantFuture, right = rhs.plannedDay ?? .distantFuture
            if left != right { return left < right }
            return (lhs.schedule?.time ?? .distantFuture) < (rhs.schedule?.time ?? .distantFuture)
        }

        static func pendingOrder(_ lhs: Row, _ rhs: Row) -> Bool {
            // The deadline groups are disjoint and all overdue deadlines
            // precede those still due today. Planned-only rows follow both.
            if lhs.todayGroup == .planned || rhs.todayGroup == .planned {
                if lhs.todayGroup != rhs.todayGroup { return rhs.todayGroup == .planned }
                return earlier(lhs, rhs)
            }
            return (lhs.item.due ?? .distantFuture) < (rhs.item.due ?? .distantFuture)
        }
    }

    struct ProjectProgress: Identifiable, Sendable {
        let id: String
        let node: Node
        let total: Int
        let finished: Int
    }

    struct Page: Sendable {
        let sources: CustomerSources
        let projectFolderID: String?
        /// Only real matches participate in actions, triage, and counters.
        let rows: [Row]
        /// The authorized outline also supports filtered lists in the workbench.
        let hierarchy: PlannerListHierarchy
        let projectIDs: [String]
        let total: Int
        let finished: Int
        let counts: [Scope: Int]
        let progress: ArraySlice<ProjectProgress>?
        let nextRefresh: Date
        fileprivate let folderDepth: Int?
        var projectItems: [PlanItem] = []

        var hasCancelled: Bool { counts[.cancelled, default: .zero] > .zero }

        /// Tab in an empty top-level draft follows the last displayed branch.
        /// An auxiliary heading cannot become a write target.
        func insertionPredecessor(in scope: Scope) -> PlanItem? {
            if scope == .all || hierarchy.isEmpty { return rows.last { $0.depth == .zero }?.item }
            guard let tree = try? hierarchy.outline(for: rows.map(\.item)),
                  let root = tree.rows.last(where: { $0.depth == .zero }), root.title == nil
            else { return nil }
            return rows.first { $0.id == root.id }?.item
        }

        /// Restrict only the displayed breadcrumb. Names can contain the
        /// printed separator, so remove the customer's actual ancestor levels.
        func relativePath(forProjectAt offset: Int) throws -> String {
            guard let progress, progress.indices.contains(offset) else { throw PlanArchivePolicy.stale }
            let node = progress[offset].node
            guard let folderDepth, node.depth > folderDepth else { throw PlanArchivePolicy.invalidSync }
            let start = folderDepth + 1
            if node.depth == start { return node.name }
            return (node.ancestors + [node.name]).dropFirst(start).joined(separator: PlanPolicy.separator)
        }

        func scopes(selected: Scope) -> [Scope] {
            let options = progress == nil ? Scope.standard : Scope.folder
            return options.filter { $0 != .cancelled || hasCancelled || selected == .cancelled }
        }
    }

    private struct Span: Sendable {
        let projects: Range<Int>
        let tasks: Range<Int>
        var folderDepth: Int? = nil
    }

    private enum Labels {
        static let query = "项目搜索词"
        static let inbox = "收件箱"
    }

    let nodes: [Node]
    private let projects: [ProjectProgress]
    private let tasks: [Row]
    private let spans: [Key: Span]
    private let allProjects: Span
    private let sources: CustomerSources
    private let catalog: OmniCatalog

    init(catalog: OmniCatalog, items: [PlanItem], sources: CustomerSources = .omni,
         workScope: PlanWorkScope = .init()) throws {
        try Task.checkCancellation()
        // Also bounds both graph depths, rejects cycles and cross-project edges.
        try catalog.validate(items: items)
        let work = try workScope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        self.sources = sources
        self.catalog = catalog
        var offsets = [String: Int](), ids = Set<UUID>()
        var local = [String: [Int]]()
        var descendants = [UUID: [Int]]()
        if sources == .all { try LocalTaskTree.check(items) }
        for (index, item) in items.enumerated() where sources.includes(item.origin) {
            try Task.checkCancellation()
            if item.origin == .omniFocus && item.missing { continue }
            try item.validate()
            guard ids.insert(item.id).inserted else { throw PlanArchivePolicy.invalidSync }
            if let remote = item.remoteID {
                offsets[remote] = index
            } else if let project = item.project {
                // Only keys encountered when walking the current directory
                // can contribute. Never use a saved title, path or inbox.
                if let parent = item.localParentID { descendants[parent, default: []].append(index) }
                else { local[project.id, default: []].append(index) }
            }
        }
        let schedules = try OmniPlanSchedules(validated: catalog, items: items)
        var children = [String: [Int]](), roots = [Key: [Int]]()
        var remoteCount = Int.zero
        for id in catalog.taskIDs {
            try Task.checkCancellation()
            guard let offset = offsets[id] else { throw PlanArchivePolicy.invalidSync }
            guard work.includes(items[offset]) else { continue }
            remoteCount += 1
            if let parent = catalog.parents[id] {
                children[parent, default: []].append(offset)
            } else {
                let key = items[offset].project.map { Key.project($0.id) } ?? .inbox
                roots[key, default: []].append(offset)
            }
        }

        // Filter before building spans, so counts, progress, search and linked
        // documents all receive the same project IDs, including empty projects.
        let folderRows = work.active ? catalog.folders.filter { work.allowsFolder($0.id) } : catalog.folders
        let projectRows = work.active ? catalog.projects.filter { work.allowsProject($0.id) } : catalog.projects
        let folders = Dictionary(grouping: folderRows, by: \.parentID)
        let assignments = Dictionary(grouping: projectRows, by: \.folderID)
        var nodes = [Node](), projects = [ProjectProgress](), tasks = [Row](), spans = [Key: Span]()
        let writable = catalog.supportsWriting

        // Keep the full source outline for the cancelled filter and permissions.
        // Only the display tree skips cancelled rows. A surviving descendant
        // belongs under its nearest visible ancestor, even in an older snapshot.
        var visibleCount = Int.zero
        func appendTasks(_ indices: [Int], depth: Int = .zero, visibleDepth: Int = .zero) throws {
            for offset in indices {
                try Task.checkCancellation()
                let item = items[offset]
                guard let id = item.remoteID else { throw PlanArchivePolicy.invalidSync }
                let next = children[id] ?? []
                let visible = item.status.countsAsWork
                let editable = writable && visible && catalog.displayOnly?.contains(id) == false
                let canAddChild = editable && (item.status == .todo || item.status == .doing)
                    && depth + 1 < PlanPolicy.maxDepth
                let position = tasks.count
                tasks.append(Row(item: item, schedule: schedules[item], currentProject: nil,
                                 depth: visibleDepth, hasChildren: false,
                                 editable: editable, canAddChild: canAddChild))
                if visible { visibleCount += 1 }
                if !next.isEmpty {
                    let initial = visibleCount
                    try appendTasks(next, depth: depth + 1, visibleDepth: visible ? visibleDepth + 1 : visibleDepth)
                    tasks[position].hasChildren = visibleCount > initial
                }
            }
        }

        // Each project contains its external forest first, then the local
        // forest. Keep cancellation and rollups consistent across both.
        var localCount = Int.zero, visibleLocal = Int.zero
        func appendLocal(_ indices: [Int], path: String, depth: Int = .zero, visibleDepth: Int = .zero) throws {
            for index in indices {
                try Task.checkCancellation()
                let item = items[index], position = tasks.count
                let schedule = item.planned.map { OmniPlanSchedule.own(day: $0, external: nil, instant: nil) }
                let visible = item.status.countsAsWork
                tasks.append(Row(item: item, schedule: schedule, currentProject: path, depth: visibleDepth,
                                 hasChildren: false, editable: false, canAddChild: false))
                localCount += 1
                if visible { visibleLocal += 1 }
                let before = visibleLocal
                if let next = descendants[item.id] {
                    try appendLocal(next, path: path, depth: depth + 1, visibleDepth: visible ? visibleDepth + 1 : visibleDepth)
                }
                tasks[position].hasChildren = visibleLocal > before
            }
        }
        func visit(_ parent: String?, path: [String]) throws {
            for folder in folders[parent] ?? [] {
                try Task.checkCancellation()
                let key = Key.folder(folder.id)
                let start = nodes.count, firstProject = projects.count, firstTask = tasks.count
                let initial = visibleCount, localStart = visibleLocal
                nodes.append(Node(id: key, name: folder.name, ancestors: path,
                                  hasChildren: folders[folder.id] != nil || assignments[folder.id] != nil, count: .zero))
                try visit(folder.id, path: path + [folder.name])
                nodes[start].count = visibleCount - initial
                nodes[start].localCount = visibleLocal - localStart
                spans[key] = Span(projects: firstProject..<projects.count, tasks: firstTask..<tasks.count,
                                  folderDepth: nodes[start].depth)
            }
            for project in assignments[parent] ?? [] {
                try Task.checkCancellation()
                let key = Key.project(project.id)
                let firstProject = projects.count, firstTask = tasks.count, initial = visibleCount
                try appendTasks(roots[key] ?? [])
                var node = Node(id: key, name: project.name, ancestors: path,
                                hasChildren: false, count: visibleCount - initial)
                if let indices = local[project.id] {
                    let localStart = visibleLocal
                    try appendLocal(indices, path: node.path)
                    node.localCount = visibleLocal - localStart
                }
                nodes.append(node)
                node.count += node.localCount
                // Disjoint spans keep this linear in the snapshot size, even
                // when a folder contains thousands of empty projects.
                var total = Int.zero, finished = Int.zero
                for row in tasks[firstTask...] where row.countsTowardProgress {
                    try Task.checkCancellation()
                    total += 1
                    if row.item.status == .done { finished += 1 }
                }
                projects.append(ProjectProgress(id: project.id, node: node, total: total, finished: finished))
                spans[key] = Span(projects: firstProject..<projects.count, tasks: firstTask..<tasks.count)
            }
        }

        // When in scope, inbox is a separate root even when empty. It must never enter
        // the project rollup or acquire an artificial project/document ID.
        if work.allowsProject(nil) {
            try appendTasks(roots[.inbox] ?? [])
            nodes.append(Node(id: .inbox, name: Labels.inbox, ancestors: [], hasChildren: false, count: visibleCount))
            spans[.inbox] = Span(projects: projects.indices, tasks: tasks.indices)
        }
        let firstProjectTask = tasks.count
        try visit(nil, path: [])
        guard tasks.count == remoteCount + localCount else { throw PlanArchivePolicy.invalidSync }
        self.allProjects = Span(projects: projects.indices, tasks: firstProjectTask..<tasks.count)
        self.nodes = nodes
        self.projects = projects
        self.tasks = tasks
        self.spans = spans
    }

    func contains(projectID: String, in folderID: String) -> Bool {
        guard let project = spans[.project(projectID)], let folder = spans[.folder(folderID)] else { return false }
        return folder.projects.contains(project.projects.lowerBound)
    }

    func visibleNodes(collapsed: Set<Key>, query: String, sourceFolderID: String? = nil) throws -> [Node] {
        try Task.checkCancellation()
        try PlanPolicy.checkInput(query, Labels.query, limit: PlannerLayout.filterLimit)
        let term = query.clean
        // Add local counts only inside the selected folder's preorder span.
        // Search and disclosure may hide ancestors but never change membership.
        var nodes = self.nodes
        if sources == .all, let sourceFolderID,
           let start = nodes.firstIndex(where: { $0.id == .folder(sourceFolderID) }) {
            let depth = nodes[start].depth
            for i in start..<nodes.endIndex {
                try Task.checkCancellation()
                if i != start && nodes[i].depth <= depth { break }
                nodes[i].count += nodes[i].localCount
            }
        }
        if term.isEmpty {
            if collapsed.isEmpty { return nodes }
            var cutoff = Int.max
            return try nodes.filter { node in
                try Task.checkCancellation()
                guard node.depth <= cutoff else { return false }
                cutoff = collapsed.contains(node.id) ? node.depth : .max
                return true
            }
        }

        // In reverse preorder the next shallower row is a matched node's
        // ancestor. Ignore folding while searching, without changing the folds.
        var matches = [Node](), ancestorDepth: Int?
        for node in nodes.reversed() {
            try Task.checkCancellation()
            if node.depth == ancestorDepth || node.path.localizedCaseInsensitiveContains(term) {
                matches.append(node)
                ancestorDepth = node.depth == .zero ? nil : node.depth - 1
            }
        }
        return matches.reversed()
    }

    func page(selection: Key?, scope: Scope, collapsed: Set<UUID>, now: Date,
              projectFolderID: String? = nil) throws -> Page {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(now)
        if let projectFolderID {
            guard case .project(let id) = selection, self.contains(projectID: id, in: projectFolderID) else {
                throw PlanArchivePolicy.stale
            }
        }
        let span: Span
        if let selection {
            guard let selected = spans[selection] else { throw PlanArchivePolicy.stale }
            span = selected
        } else {
            span = allProjects
        }
        let day = PlanFilter(scope: .day, focus: now).interval
        guard day.end > now else { throw PlanPolicy.invalid }
        let week = PlanFilter(scope: .week, focus: now).interval
        func contains(_ date: Date?, in interval: DateInterval) -> Bool {
            guard let date else { return false }
            return date >= interval.start && date < interval.end
        }

        var rows = [Row](), cutoff = Int.max
        var total = 0, finished = 0
        let folder: Bool
        if case .folder = selection { folder = true } else { folder = false }
        let activeSources: CustomerSources = folder || projectFolderID != nil ? sources : .omni
        var hierarchyItems = [PlanItem]()
        let includeWork = scope != .cancelled
        var counts = Dictionary(uniqueKeysWithValues: Scope.standard.map { ($0, Int.zero) })
        if folder {
            counts[.pending] = .zero
            counts[.overdue] = .zero
        }
        var nextRefresh = day.end
        func appendFlat(_ row: Row) {
            // Filtering changes display depth only. Write permissions still
            // depend on the original depth in the OmniFocus outline.
            var flat = row
            flat.depth = .zero
            flat.hasChildren = false
            rows.append(flat)
        }
        for var row in tasks[span.tasks] {
            try Task.checkCancellation()
            let item = row.item
            guard activeSources.includes(item.origin) else { continue }
            // Capture only this directory and source partition before applying
            // dates. Never recover a cancelled parent in work or vice versa.
            if item.status.countsAsWork == includeWork { hierarchyItems.append(item) }
            guard item.status.countsAsWork else {
                counts[.cancelled, default: .zero] += 1
                if scope == .cancelled { appendFlat(row) }
                continue
            }
            counts[.all, default: .zero] += 1
            // A parent represents its children. Counting both would inflate
            // project progress. Folding and date filters never change this rate.
            if row.countsTowardProgress {
                total += 1
                if item.status == .done { finished += 1 }
            }
            let today = (item.status == .todo || item.status == .doing) && contains(row.plannedDay, in: day)
            let group = OmniTodayIndex.group(for: item, schedule: row.schedule, at: now, day: day)
            let completed = group == .completed
            let planned = contains(row.plannedDay, in: week)
            let pending = group != nil && !completed
            if folder {
                row.todayGroup = group
                if pending { counts[.pending, default: .zero] += 1 }
                if group == .overdue { counts[.overdue, default: .zero] += 1 }
                if group == .dueToday, let due = item.due, !PlanDeadline.isDateOnly(item) {
                    nextRefresh = min(nextRefresh, due.addingTimeInterval(OmniTodayIndex.afterDeadline))
                }
            }
            if today { counts[.today, default: .zero] += 1 }
            if completed { counts[.completed, default: .zero] += 1 }
            if planned { counts[.week, default: .zero] += 1 }
            if scope == .all {
                guard row.depth <= cutoff else { continue }
                rows.append(row)
                cutoff = collapsed.contains(row.id) ? row.depth : .max
            } else if (scope == .today && today) || (scope == .completed && completed) || (scope == .week && planned)
                        || (folder && ((scope == .pending && pending) || (scope == .overdue && group == .overdue))) {
                appendFlat(row)
            }
        }
        // The first chronological match orders each branch in filtered lists.
        switch scope {
        case .today, .week: rows.sort(by: Row.earlier)
        case .pending, .overdue: rows.sort(by: Row.pendingOrder)
        case .completed where folder:
            rows.sort { ($0.item.completed ?? .distantPast) > ($1.item.completed ?? .distantPast) }
        default: break
        }
        try Task.checkCancellation()
        let selected = projects[span.projects]
        let projectIDs = selected.map(\.id)
        let projectItems: [PlanItem]
        if case .project(let id) = selection, includeWork, projectIDs == [id] {
            projectItems = hierarchyItems
        } else {
            projectItems = []
        }
        let hierarchy = try PlannerListHierarchy(items: hierarchyItems, catalog: catalog)
        return Page(sources: activeSources, projectFolderID: projectFolderID, rows: rows, hierarchy: hierarchy,
                    projectIDs: projectIDs,
                    total: total, finished: finished, counts: counts,
                    progress: folder ? selected : nil, nextRefresh: nextRefresh, folderDepth: span.folderDepth,
                    projectItems: projectItems)
    }
}
