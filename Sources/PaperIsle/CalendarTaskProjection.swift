import Foundation
import IsleCore
import OSLog

/// One validated plan snapshot serves both the mapping editor and synchronization.
/// Calendar labels are presentation data. Only stable, source-qualified IDs route a task.
struct CalendarTaskProjection: Sendable {
    struct Project: Identifiable, Hashable, Sendable {
        let id: String
        let origin: PlanOrigin
        let name: String
        var fullName: String
        var isFolder = false
    }

    struct Candidate: Sendable {
        let item: PlanItem
        let calendarID: String?
        let interval: DateInterval?
        var invalidTime = false
        var partBounds: GanttDateBounds?
    }

    /// Share the same full-snapshot leaf and occurrence rules between the task
    /// menu, outbound projection, and final validation of a move from Calendar.
    struct Eligibility: Sendable {
        private let settings: PlanCapacitySettings
        private let localParents: Set<UUID>
        private let hasCatalog: Bool
        private let hasStates: Bool
        private let access: OmniCompletionAccess

        init(items: [PlanItem], catalog: OmniCatalog?, settings: PlanCapacitySettings) {
            self.settings = settings
            localParents = Set(items.compactMap(\.localParentID))
            hasCatalog = catalog != nil
            hasStates = catalog?.completionStates != nil
            access = OmniCompletionAccess(enabled: catalog != nil, catalog: catalog, items: items)
        }

        private func restriction(_ item: PlanItem) -> Problem? {
            guard !item.missing, !localParents.contains(item.id),
                  !GanttScheduleSpan.isMilestone(item, settings: settings) else {
                return CalendarTaskMove.unavailable
            }
            guard item.origin == .omniFocus else { return nil }
            guard hasCatalog, item.remoteID != nil else { return OmniWritePolicy.refresh }
            switch access.marker(item) {
            case .past: return OmniCompletionAccess.history
            case .group, .repeatingGroup: return CalendarTaskMove.unavailable
            case nil, .repeating: break
            }
            // A completed or cancelled leaf can still close an existing link.
            guard item.isUnfinished else { return nil }
            guard hasStates else { return OmniWritePolicy.refresh }
            return access.restriction(item)
        }

        func allows(_ item: PlanItem) -> Bool { restriction(item) == nil }

        func check(_ item: PlanItem) throws {
            guard item.isUnfinished else { throw CalendarTaskMove.unavailable }
            if let error = restriction(item) { throw error }
        }
    }

    let projects: [Project]
    /// A new instance of a repeating task may have the same task ID as the previous one.
    let tasks: [UUID: Candidate]

    private struct Key: Hashable {
        enum Kind: String { case project, folder }
        private static let separator = "\u{0}"
        let origin: PlanOrigin
        let rawID: String
        var kind: Kind = .project

        var digest: String {
            LibraryFormat.sha(Data([origin.rawValue, kind.rawValue, rawID].joined(separator: Self.separator).utf8))
        }
    }

    private struct Directory {
        var choices = [Key: Project]()
        var parents = [String: String]()
        var folders = [String: String]()

        mutating func insert(_ facet: PlanFacet, origin: PlanOrigin, kind: Key.Kind = .project) throws {
            let key = Key(origin: origin, rawID: facet.id, kind: kind)
            if let previous = choices[key] {
                // Locally generated project IDs are insensitive to case and canonical composition.
                guard previous.fullName == facet.fullName ||
                        Organization.key(previous.fullName) == Organization.key(facet.fullName)
                else { throw PlanPolicy.invalid }
                return
            }
            choices[key] = Project(id: key.digest, origin: origin, name: facet.name,
                                   fullName: facet.fullName, isFolder: kind == .folder)
        }

        func target(for item: PlanItem, config: CalendarSyncConfig) -> String? {
            guard let id = item.project?.id else { return config.defaultCalendarID }
            let key = Key(origin: item.origin, rawID: id)
            if let project = choices[key], let target = config.mappings[project.id] { return target }
            // Only OmniFocus tasks inherit a folder rule. The directory has already been
            // checked for cycles and orphaned IDs. Never fall back by comparing labels.
            var current = item.origin == .omniFocus ? folders[id] : nil
            while let folder = current {
                let key = Key(origin: .omniFocus, rawID: folder, kind: .folder)
                if let group = choices[key], let target = config.mappings[group.id] { return target }
                current = parents[folder]
            }
            return config.defaultCalendarID
        }

        func sortedProjects() throws -> [Project] {
            var result = [Project]()
            for origin in PlanOrigin.allCases {
                let entries = choices.values.filter { $0.origin == origin }
                var paths = [String: [String]]()
                for entry in entries { paths[entry.fullName, default: []].append(entry.id) }
                let suffixes = try PlanProjectLabels.distinguish(paths)
                for var entry in entries {
                    if let suffix = suffixes[entry.id] { entry.fullName += suffix }
                    result.append(entry)
                }
            }
            return try result.sorted {
                try Task.checkCancellation()
                if $0.origin != $1.origin { return $0.origin.rawValue < $1.origin.rawValue }
                let order = $0.fullName.localizedStandardCompare($1.fullName)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }
    }

    init(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
         omniEnabled: Bool, config: CalendarSyncConfig, calendar: Calendar = PlanPolicy.calendar) throws {
        try Task.checkCancellation()
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        try config.validate()
        try preferences.validate()
        let source = omniEnabled ? catalog : nil
        let work = try preferences.workScope.resolve(catalog: source)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        var ids = Set<UUID>(), occurrences = Set<UUID>(), remote = Set<String>()
        for item in items {
            try Task.checkCancellation()
            try item.validate()
            guard ids.insert(item.id).inserted, occurrences.insert(item.reviewIdentity).inserted else {
                throw PlanArchivePolicy.invalidSync
            }
            if let id = item.remoteID, !remote.insert(id).inserted { throw PlanArchivePolicy.invalidSync }
        }
        try LocalTaskTree.check(items)
        try WeekIdentities.validate(items)
        try source?.validate(items: items)

        var directory = Directory()
        var current = [String: PlanFacet]()
        if let source {
            let facets = try source.directoryFacets(includeFolders: true)
            for folder in source.folders { directory.parents[folder.id] = folder.parentID }
            for project in source.projects { directory.folders[project.id] = project.folderID }
            for folder in facets.folders where work.allowsFolder(folder.id) {
                try Task.checkCancellation()
                try directory.insert(folder, origin: .omniFocus, kind: .folder)
            }
            for project in facets.projects where work.allowsProject(project.id) {
                try Task.checkCancellation()
                current[project.id] = project
                try directory.insert(project, origin: .omniFocus)
            }
        }
        // Always offer the entire permitted directory, even while a source is deselected.
        for item in items where item.origin != .omniFocus && work.includes(item) {
            try Task.checkCancellation()
            if let project = item.project {
                try directory.insert(current[project.id] ?? project, origin: item.origin)
            }
        }
        projects = try directory.sortedProjects()

        let settings = preferences.effectiveCapacity
        let eligibility = Eligibility(items: items, catalog: source, settings: settings)
        let limits = items.contains { $0.scheduleParts != nil }
            ? try GanttDateBounds.Index(timeBlocks: items, catalog: source) : nil
        var rows = [UUID: Candidate]()
        var invalidTimes = Int.zero
        for item in items where !item.missing && config.origins.contains(item.origin) && work.includes(item) {
            try Task.checkCancellation()
            guard eligibility.allows(item) else { continue }
            let destination = directory.target(for: item, config: config)
            var row = Candidate(item: item, calendarID: destination, interval: nil)
            if item.status.countsAsWork {
                do {
                    let interval = try CalendarTaskMove.interval(for: item, catalog: source,
                                                                 settings: settings, calendar: calendar)
                    row = Candidate(item: item, calendarID: destination, interval: interval)
                    if item.scheduleParts != nil { row.partBounds = try limits?.resolve(item) }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    row.invalidTime = true
                    invalidTimes += 1
                }
            }
            rows[item.reviewIdentity] = row
        }
        tasks = rows
        let projectCount = projects.count
        CalendarSyncPolicy.log.debug("Calendar projection ready, projects=\(projectCount, privacy: .public), tasks=\(rows.count, privacy: .public), invalid times=\(invalidTimes, privacy: .public)")
    }
}
