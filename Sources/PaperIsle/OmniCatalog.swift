import Foundation
import IsleCore

/// A single read returns both the directory (including empty nodes) and its tasks.
/// IDs belong to their own namespaces. Names and paths are display data only.
struct OmniSnapshot: Sendable {
    let items: [OmniPlanRecord]
    let catalog: OmniCatalog
}

struct OmniCatalog: Codable, Equatable, Sendable {
    struct Folder: Codable, Equatable, Sendable, Identifiable {
        let id: String
        let name: String
        let parentID: String?
    }

    enum ProjectStatus: String, Codable, Equatable, Sendable {
        case active, onHold, done, dropped
    }

    enum OmniAvailability: String, Codable, Equatable, Sendable {
        case available, next, blocked, dueSoon, overdue, completed, dropped
    }

    struct ReviewInterval: Codable, Equatable, Sendable {
        enum Unit: String, Codable, Sendable { case days, weeks, months, years }
        static let range = 1...Int(UInt16.max)
        let steps: Int
        let unit: Unit
    }

    struct TagMeta: Codable, Equatable, Sendable {
        enum Status: String, Codable, Sendable { case active, onHold, dropped }
        let status: Status?
        let allowsNextAction: Bool?
    }

    struct Perspective: Codable, Equatable, Sendable, Identifiable {
        let id: String
        let name: String
    }

    struct TaskMeta: Codable, Equatable, Sendable {
        let estimatedMinutes: Int?
        let deferDate: Date?
        let flagged: Bool
        let availability: OmniAvailability
        let sequential: Bool
        var addedAt: Date?
        var completedByChildren: Bool?
        var effectiveDueDate: Date?
        var effectiveDeferDate: Date?

        init(estimatedMinutes: Int? = nil, deferDate: Date? = nil, flagged: Bool = false,
             availability: OmniAvailability = .available, sequential: Bool = false) {
            self.estimatedMinutes = estimatedMinutes
            self.deferDate = deferDate
            self.flagged = flagged
            self.availability = availability
            self.sequential = sequential
        }

        func validate() throws {
            if let estimatedMinutes, !PlanCapacitySettings.estimatedRange.contains(estimatedMinutes) {
                throw PlanArchivePolicy.invalidSync
            }
            try PlanPolicy.validateDate(deferDate)
            try PlanPolicy.validateDate(addedAt)
            try PlanPolicy.validateDate(effectiveDueDate)
            try PlanPolicy.validateDate(effectiveDeferDate)
        }
    }

    struct Project: Codable, Equatable, Sendable, Identifiable {
        let id: String
        let name: String
        let folderID: String?
        var status: ProjectStatus? = nil
        var dueDate: Date? = nil
        var sequential: Bool? = nil
        var deferDate: Date?
        var completedByChildren: Bool?
        var reviewInterval: ReviewInterval?
        var nextReviewDate: Date?
        var lastReviewDate: Date?
        var addedAt: Date?
        var revisionDate: Date?
        var nativeReview: Bool?
        var repeating: Bool?

        init(id: String, name: String, folderID: String?,
             status: ProjectStatus? = nil, dueDate: Date? = nil, sequential: Bool? = nil) {
            self.id = id
            self.name = name
            self.folderID = folderID
            self.status = status
            self.dueDate = dueDate
            self.sequential = sequential
        }
    }

    /// Preserve the exact Omni Automation revision, including sub-second changes.
    /// A null revision is distinct from a missing field in a partial snapshot.
    struct CompletionState: Codable, Equatable, Sendable {
        private enum CodingKeys: CodingKey { case repeating, past, modified, recurrence }
        private static let millisecondsPerSecond: TimeInterval = 1_000
        let repeating: Bool
        let past: Bool
        let modified: Int64?
        /// A repeating task without a supported rule is still a series.
        /// Its original rule stays in OmniFocus and cannot be edited here.
        let recurrence: OmniRepeatRule?

        init(repeating: Bool, past: Bool, modified: Int64?, recurrence: OmniRepeatRule? = nil) {
            self.repeating = repeating
            self.past = past
            self.modified = modified
            self.recurrence = recurrence
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            repeating = try fields.decode(Bool.self, forKey: .repeating)
            past = try fields.decode(Bool.self, forKey: .past)
            modified = try fields.decode(Int64?.self, forKey: .modified)
            if fields.contains(.recurrence), try !fields.decodeNil(forKey: .recurrence) {
                guard repeating else { throw PlanArchivePolicy.invalidSync }
                // Preserve the row on unsupported or malformed rule details.
                // Never keep unvalidated rule strings in the local archive.
                recurrence = try? fields.decode(OmniRepeatRule.self, forKey: .recurrence)
            } else {
                recurrence = nil
            }
            try validate()
        }

        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(repeating, forKey: .repeating)
            try fields.encode(past, forKey: .past)
            try fields.encode(modified, forKey: .modified)
            try fields.encode(recurrence, forKey: .recurrence)
        }

        func validate() throws {
            if let recurrence {
                guard repeating else { throw PlanArchivePolicy.invalidSync }
                try recurrence.validate()
            }
            try Self.validateRevision(modified)
        }

        static func validateRevision(_ modified: Int64?) throws {
            guard let modified else { return }
            guard modified >= .zero else { throw PlanArchivePolicy.invalidSync }
            try PlanPolicy.validateDate(Date(timeIntervalSince1970: TimeInterval(modified) / Self.millisecondsPerSecond))
        }
    }

    let folders: [Folder]
    let projects: [Project]
    /// Source order also determines sibling order. Project root tasks are excluded.
    let taskIDs: [String]
    let parents: [String: String]
    // Pre-writeback v3 archives lack all three. An empty collection means the
    // property was read successfully and no matching values exist.
    var tags: [PlanFacet]? = nil
    var plannedDates: [String: Date]? = nil
    /// These titles were normalized for display. Never edit them using the
    /// display text as an optimistic concurrency token for the original name.
    var displayOnly: Set<String>? = nil
    /// Legacy catalogs omit these fields. A new catalog covers every live task.
    var completionStates: [String: CompletionState]? = nil
    /// Extended per-task metadata (duration, defer date, flag, availability, sequential).
    var taskMeta: [String: TaskMeta]? = nil
    var mutuallyExclusiveTagIDs: Set<String>? = nil
    var droppedTagIDs: Set<String>? = nil
    /// Reconstructible observations only. Older plan formats may omit them.
    var capabilities: OmniCapabilities? = nil
    var tagMeta: [String: TagMeta]? = nil
    var perspectives: [Perspective]? = nil
    static let maxPerspectives = PlanPolicy.maxRemote

    var hasExtendedMetadata: Bool {
        taskMeta != nil || projects.contains { $0.status != nil || $0.dueDate != nil || $0.sequential != nil }
    }

    static let maxFolders = PlanPolicy.maxRemote
    static let maxProjects = PlanPolicy.maxRemote
    static let maxTags = PlanPolicy.maxRemote
    static let unnamedTask = "未命名任务"

    private typealias TaskInfo = (id: String, project: PlanFacet?, tags: [PlanFacet], planned: Date?)

    /// Live sync rows and the on-disk plan cache must describe the same graph.
    /// Previously removed tasks retained for review are outside the live directory.
    func validate(items: [PlanItem]) throws {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try validate(tasks: items.compactMap { item in
            guard item.origin == .omniFocus, !item.missing else { return nil }
            guard let id = item.remoteID else { throw PlanArchivePolicy.invalidSync }
            return (id, item.project, item.tags, item.remotePlan)
        }, exactDates: false)
    }

    func validate(records: [OmniPlanRecord]) throws {
        guard records.count <= PlanPolicy.maxRemote else { throw PlanArchivePolicy.invalidSync }
        try validate(tasks: records.map { ($0.id, $0.project, $0.tags, $0.planned) }, exactDates: true)
    }

    /// Build choices directly from the catalog, including projects without
    /// tasks. A display path can be shared by two distinct project IDs.
    func projectFacets() throws -> [PlanFacet] {
        try directoryFacets(includeFolders: false).projects
    }

    func directoryFacets(includeFolders: Bool) throws -> (folders: [PlanFacet], projects: [PlanFacet]) {
        let invalid = PlanArchivePolicy.invalidSync
        guard folders.count <= Self.maxFolders, projects.count <= Self.maxProjects else { throw invalid }

        var folderIndex = [String: Folder]()
        for folder in folders {
            guard TaskLinkPolicy.validID(folder.id),
                  folderIndex.updateValue(folder, forKey: folder.id) == nil else { throw invalid }
            try PlanPolicy.check(folder.name, "文件夹名称", limit: PlanPolicy.maxFacet)
        }
        // Walk bounded chains even for folders with no children to reject cycles
        // and orphaned subtrees before handing the graph to a recursive view.
        func path(_ id: String?, suffix: [String]) throws -> [String] {
            var current = id
            var parts = suffix
            while let key = current {
                guard parts.count < PlanPolicy.maxDepth, let node = folderIndex[key] else { throw invalid }
                parts.append(node.name)
                current = node.parentID
            }
            return parts.reversed()
        }
        var directory = [PlanFacet]()
        for folder in folders {
            try Task.checkCancellation()
            let parts = try path(folder.id, suffix: [])
            if includeFolders { directory.append(PlanFacet(id: folder.id, path: parts)) }
        }
        var projectIDs = Set<String>()
        let choices = try projects.map { project in
            try Task.checkCancellation()
            guard TaskLinkPolicy.validID(project.id), projectIDs.insert(project.id).inserted else { throw invalid }
            try PlanPolicy.check(project.name, "项目名称", limit: PlanPolicy.maxFacet)
            try PlanPolicy.validateDate(project.dueDate)
            try PlanPolicy.validateDate(project.deferDate)
            try PlanPolicy.validateDate(project.addedAt)
            try PlanPolicy.validateDate(project.revisionDate)
            try PlanPolicy.validateDate(project.nextReviewDate)
            try PlanPolicy.validateDate(project.lastReviewDate)
            if let interval = project.reviewInterval, !ReviewInterval.range.contains(interval.steps) { throw invalid }
            return PlanFacet(id: project.id, path: try path(project.folderID, suffix: [project.name]))
        }
        return (directory, choices)
    }

    static func tagPaths(_ tags: [PlanFacet]) throws -> [String: [String]] {
        let invalid = PlanArchivePolicy.invalidSync
        guard tags.count <= maxTags else { throw invalid }
        var paths = [String: [String]](), unique = Set<[String]>()
        for tag in tags {
            try tag.validate()
            guard paths.updateValue(tag.path, forKey: tag.id) == nil,
                  unique.insert(tag.path).inserted else { throw invalid }
        }
        for tag in tags where tag.path.count > 1 {
            guard unique.contains(Array(tag.path.dropLast())) else { throw invalid }
        }
        return paths
    }

    private func validate(tasks: [TaskInfo], exactDates: Bool) throws {
        let invalid = PlanArchivePolicy.invalidSync
        guard taskIDs.count <= PlanPolicy.maxRemote, taskIDs.count == tasks.count,
              parents.count <= tasks.count, (tags == nil) == (plannedDates == nil),
              (tags == nil) == (displayOnly == nil),
              (plannedDates?.count ?? .zero) <= tasks.count,
              (displayOnly?.count ?? .zero) <= tasks.count else { throw invalid }
        let projects = try projectFacets()
        let paths = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.path) })
        let knownTags = try tags.map(Self.tagPaths)
        if let tagMeta {
            guard let knownTags, tagMeta.count <= knownTags.count else { throw invalid }
            for (id, meta) in tagMeta {
                guard knownTags[id] != nil, meta.status != nil || meta.allowsNextAction != nil else { throw invalid }
                if let status = meta.status, let droppedTagIDs,
                   droppedTagIDs.contains(id) != (status == .dropped) { throw invalid }
            }
        }
        if let perspectives {
            guard perspectives.count <= Self.maxPerspectives else { throw invalid }
            var seen = Set<String>()
            for row in perspectives {
                guard TaskLinkPolicy.validID(row.id), seen.insert(row.id).inserted else { throw invalid }
                try PlanPolicy.check(row.name, "透视名称", limit: PlanPolicy.maxFacet)
            }
        }

        let ids = Set(taskIDs)
        guard ids.count == taskIDs.count, ids.isSuperset(of: parents.keys) else { throw invalid }
        if let displayOnly { guard displayOnly.isSubset(of: ids) else { throw invalid } }
        if let mutuallyExclusiveTagIDs {
            guard let knownTags, mutuallyExclusiveTagIDs.count <= knownTags.count,
                  mutuallyExclusiveTagIDs.isSubset(of: knownTags.keys) else { throw invalid }
        }
        if let droppedTagIDs {
            guard let knownTags, droppedTagIDs.count <= knownTags.count,
                  droppedTagIDs.isSubset(of: knownTags.keys) else { throw invalid }
        }
        if let completionStates {
            guard tags != nil, completionStates.count == ids.count,
                  ids.isSuperset(of: completionStates.keys) else { throw invalid }
            for state in completionStates.values { try state.validate() }
        }
        if let taskMeta {
            guard tags != nil, taskMeta.count == ids.count,
                  ids.isSuperset(of: taskMeta.keys) else { throw invalid }
            for meta in taskMeta.values { try meta.validate() }
        }
        if let plannedDates {
            guard ids.isSuperset(of: plannedDates.keys) else { throw invalid }
            for date in plannedDates.values { try PlanPolicy.validateDate(date) }
        }
        var seen = Set<String>(), memberships = [String: String]()
        for task in tasks {
            guard TaskLinkPolicy.validID(task.id), ids.contains(task.id), seen.insert(task.id).inserted else {
                throw invalid
            }
            // Before history IDs were supported, legacy readers could not
            // accept these tasks at all. Never downgrade one to a live action.
            if TaskLinkPolicy.isOccurrenceID(task.id), completionStates?[task.id]?.past != true {
                throw invalid
            }
            if let project = task.project {
                guard paths[project.id] == project.path else { throw invalid }
                memberships[task.id] = project.id
            }
            if let knownTags, let plannedDates {
                guard task.tags.allSatisfy({ knownTags[$0.id] == $0.path }) else { throw invalid }
                let exact = plannedDates[task.id]
                // remotePlan in a local archive is midnight in the zone where
                // it was imported. Never re-normalize it in today's time zone.
                guard (task.planned == nil) == (exact == nil),
                      !exactDates || exact == task.planned else { throw invalid }
            }
        }
        for child in parents.keys {
            var current = child
            var depth = 1
            while let parent = parents[current] {
                guard depth < PlanPolicy.maxDepth, ids.contains(parent),
                      memberships[child] == memberships[parent] else { throw invalid }
                current = parent
                depth += 1
            }
        }
    }
}
