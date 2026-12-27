import Foundation
import IsleCore
import OSLog

/// These choices stay in the confirmation sheet. Only the selected title,
/// task fields and guarded destination enter the OmniFocus writer.
struct MeetingProjectOptions: Equatable, Sendable {
    static let tagLimit = PlanPolicy.maxTags
    var projectID: String?
    var tagIDs: [String] = []
    var planned: Date?
    var due: Date?
    var estimatedMinutes: Int?
    var customerID: String?

    private enum Summary {
        static let unset = "未设置", tagSeparator = "、", line = "\n"
        static let planned = "计划时间", due = "截止时间", estimate = "预计用时"
        static func field(_ label: String, _ value: String?) -> String {
            label + PlanReport.Format.space + (value ?? unset)
        }
        static func date(_ date: Date) -> String { date.formatted(date: .numeric, time: .standard) }
        static func minutes(_ value: Int) -> String { "\(value) 分钟" }
    }

    static func projects(catalog: OmniCatalog, work: PlanWorkScope, customerID: String? = nil) throws -> [PlanFacet] {
        let scope = try MeetingTaskScope(catalog: catalog, work: work, customerID: customerID)
        return try projects(catalog: catalog, scope: scope)
    }

    static func projects(catalog: OmniCatalog, scope: MeetingTaskScope) throws -> [PlanFacet] {
        guard catalog.supportsWriting, let directory = scope.directory else { throw OmniWritePolicy.refresh }
        let eligible = Set(catalog.projects.lazy.filter {
            scope.activeProjectIDs.contains($0.id) && $0.repeating == false && SOPRun.validID($0.id)
        }.map(\.id))
        return try directory.projects.filter { project in
            try Task.checkCancellation()
            guard eligible.contains(project.id), let folders = try scope.folderPath(for: project.id) else { return false }
            return folders.allSatisfy(SOPRun.validID)
        }
    }

    static func tags(catalog: OmniCatalog) throws -> [PlanFacet] {
        guard catalog.supportsWriting, let tags = catalog.tags else { throw OmniWritePolicy.refresh }
        _ = try OmniCatalog.tagPaths(tags)
        return try availableTags(tags, in: catalog)
    }

    // Match the writer's treatment of a dropped ancestor without scanning
    // the entire tag directory separately for every option in the picker.
    private static func availableTags(_ tags: [PlanFacet], in catalog: OmniCatalog) throws -> [PlanFacet] {
        let blocked = Set(tags.lazy.filter {
            !SOPRun.validID($0.id) || catalog.droppedTagIDs?.contains($0.id) == true ||
                catalog.tagMeta?[$0.id]?.status == .dropped
        }.map(\.path))
        guard !blocked.isEmpty else { return tags }
        return try tags.filter { tag in
            try Task.checkCancellation()
            return !tag.path.indices.contains { blocked.contains(Array(tag.path[...$0])) }
        }
    }

    private func resolve(catalog: OmniCatalog, work: PlanWorkScope) throws
        -> (project: ExecutionRoute.Project, directory: OmniFolderIndex) {
        guard let projectID else { throw OmniWritePolicy.missingProject }
        guard SOPRun.validID(projectID), customerID.map(SOPRun.validID) ?? true,
              tagIDs.count <= Self.tagLimit, tagIDs.allSatisfy(SOPRun.validID),
              Set(tagIDs).count == tagIDs.count else { throw OmniWritePolicy.invalidChoice }
        try PlanPolicy.validateDate(planned)
        try PlanPolicy.validateDate(due)
        if let planned, PlanDeadline.conflicts(day: planned, due: due) { throw PlanDeadline.exceeded }
        if let estimatedMinutes, !PlanCapacitySettings.estimatedRange.contains(estimatedMinutes) {
            throw PlanCapacitySettings.invalid
        }
        guard catalog.supportsWriting, planned == nil || catalog.capabilities?.planned != false
        else { throw OmniWritePolicy.refresh }
        let scope = try MeetingTaskScope(catalog: catalog, work: work, customerID: customerID)
        guard scope.allows(projectID) else { throw PlanWorkScope.outside }
        guard let directory = scope.directory, scope.activeProjectIDs.contains(projectID),
              let project = catalog.projects.first(where: { $0.id == projectID }),
              project.repeating == false, let revision = project.revisionDate,
              let folders = try scope.folderPath(for: projectID), folders.allSatisfy(SOPRun.validID)
        else { throw OmniWritePolicy.invalidChoice }
        if !tagIDs.isEmpty {
            try catalog.checkTagSelection(tagIDs)
            let eligible = try Self.availableTags(directory.tags, in: catalog)
            guard Set(tagIDs).isSubset(of: eligible.lazy.map(\.id)) else { throw OmniWritePolicy.invalidChoice }
        }
        return (.init(id: projectID, name: project.name, folders: folders, modified: revision), directory)
    }

    @MainActor func change(title: String, store: PlanStore) throws -> OmniTaskChange {
        try TaskLinkPolicy.validateTitle(title)
        try store.checkRevision(store.generation)
        guard let catalog = store.catalog else { throw OmniWritePolicy.refresh }
        let (project, _) = try resolve(catalog: catalog, work: store.preferences.workScope)
        let values = OmniTaskValues(title: title, projectID: project.id, parentID: nil, tagIDs: tagIDs,
                                    planned: planned, due: due, completed: false, estimatedMinutes: estimatedMinutes)
        let change = OmniTaskChange(id: nil, before: nil, after: values, note: nil,
                                    execution: .init(source: nil, destination: project))
        try change.validate()
        MeetingPolicy.log.debug("Validated meeting project destination and creation fields")
        return change
    }

    func summary(catalog: OmniCatalog) throws -> String {
        let (project, directory) = try resolve(catalog: catalog, work: .init())
        guard let path = directory.projectNames[project.id] else { throw OmniWritePolicy.invalidChoice }
        let labels = try tagIDs.map { id in
            guard let label = directory.tagNames[id] else { throw OmniWritePolicy.invalidChoice }
            return label
        }
        return [
            Summary.field(PlanGroup.project.label, path),
            Summary.field(PlanGroup.tag.label, labels.isEmpty ? nil : labels.joined(separator: Summary.tagSeparator)),
            Summary.field(Summary.planned, planned.map(Summary.date)),
            Summary.field(Summary.due, due.map(Summary.date)),
            Summary.field(Summary.estimate, estimatedMinutes.map(Summary.minutes))
        ].joined(separator: Summary.line)
    }
}
