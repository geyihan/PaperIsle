import Foundation
import IsleCore
import OSLog

/// One immutable snapshot for a sheet. Directory names are display values only.
struct PlanCreationRequest: Identifiable, Sendable {
    let id = UUID()
    let version: UUID
    let day: Date?
    var filter = PlanFilter()
    var ganttProjects = Set<String>()
    var projectID: String?
    var tagID: String?
    var preferOmni = false
    var seed: PlanItem?
    var insertion: LocalInsertion?
    var quadrant: PlanQuadrant?

    private static let inbox = GanttProjection.unassignedKey(for: .omniFocus)
    private static let unassigned = GanttProjection.unassignedKey(for: .local)
    private static let none: Set<String> = [inbox, unassigned, PlanProjection.unassigned]

    private func scope(group: PlanGroup, selected: Set<String>, customer: OmniFolderIndex.Resolution?,
                       available: Set<String>) throws -> Set<String>? {
        guard ganttProjects.count <= PlanPolicy.maxItems,
              ganttProjects.allSatisfy({ $0 == Self.inbox || $0 == Self.unassigned || TaskLinkPolicy.validID($0) })
        else { throw PlanPolicy.invalid }
        // Keep the unassigned calendar bucket in the intersection until
        // a concrete Gantt row has narrowed it to inbox or local unassigned.
        var result = customer?.projectIDs
        var groups = [ganttProjects]
        if group == .project { groups.append(selected) }
        if let projectID { groups.append([projectID]) }
        for group in groups where !group.isEmpty {
            var ids = group.subtracting(Self.none)
            guard ids.isSubset(of: available) else { throw OmniWritePolicy.invalidChoice }
            if let customer, !ids.isSubset(of: customer.projectIDs) { throw OmniWritePolicy.invalidChoice }
            if ids.count != group.count { ids.insert(PlanProjection.unassigned) }
            result = result?.intersection(ids) ?? ids
        }
        if result == [PlanProjection.unassigned] {
            guard ganttProjects.count <= OmniWritePolicy.one else { throw OmniWritePolicy.missingProject }
            return nil
        }
        result?.remove(PlanProjection.unassigned)
        if let result, result.isEmpty { throw OmniWritePolicy.emptyScope }
        return result
    }

    func resolve(items: [PlanItem], preferences: PlanPreferences, catalog: OmniCatalog?,
                 enabled: Bool, pending: Bool = false, now: Date = .now) throws -> PlanCreationDraft {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(day)
        guard items.count < PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        if let seed {
            try seed.validate()
            guard seed.origin == .local, seed.key != nil, seed.original == nil, seed.moves.isEmpty,
                  !items.contains(where: { $0.id == seed.id }) else { throw PlanArchivePolicy.stale }
        }
        for id in [projectID, tagID].compactMap({ $0 }) where !TaskLinkPolicy.validID(id) {
            throw OmniWritePolicy.invalidChoice
        }
        let selection = try filter.validatedSelection(preferences: preferences)
        let directory = enabled ? catalog : nil
        let work = try preferences.workScope.resolve(catalog: directory)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        let customer = try filter.customerResolution(in: directory, work: work)
        let projects = try directory?.projectFacets() ?? []
        let tags = directory?.tags ?? []
        _ = try OmniCatalog.tagPaths(tags)
        if let insertion {
            guard seed == nil, !preferOmni, day == insertion.anchor.planned,
                  work.includes(insertion.anchor), customer?.includes(insertion.anchor) ?? true,
                  filter.source == nil || filter.source == .local else { throw PlanArchivePolicy.stale }
            let tree = try LocalTaskTree(items)
            let item = try tree.draft(nextTo: insertion.anchor, insertion: insertion.kind)
            let project = item.project.map { [$0] } ?? []
            let local = PlanForm(item, choices: items, catalogTags: tags, projectChoices: project,
                                 requiresProject: !project.isEmpty)
            PlanWorkflow.log.debug("Prepared local task next to a verified row, child=\(insertion.kind == .child)")
            return PlanCreationDraft(local: local, useOmni: false, clock: now)
        }
        let choices = PlanWorkflow.facets(items, group: .project, catalogProjects: projects)
            .filter { work.allowsProject($0.id) }
        let available = Set(choices.map(\.id))
        var allowed = try scope(group: preferences.group, selected: selection, customer: customer,
                                available: available)
        if !work.allowsProject(nil) {
            guard !available.isEmpty else { throw OmniWritePolicy.emptyScope }
            if allowed == nil { allowed = available }
        }
        if let project = seed?.project, !work.allowsProject(project.id) { throw OmniWritePolicy.invalidChoice }
        let limited = allowed.map { ids in choices.filter { ids.contains($0.id) } } ?? choices
        // No automatic destination for a multi-selection, even if just one
        // candidate remains after intersecting the calendar and timeline.
        let multiple = ganttProjects.count > OmniWritePolicy.one ||
            (preferences.group == .project && selection.count > OmniWritePolicy.one && ganttProjects.isEmpty)
        var item = seed ?? PlanItem(title: "")
        item.planned = day.map(PlanPolicy.calendar.startOfDay(for:))
        if allowed != nil, !multiple, limited.count == OmniWritePolicy.one { item.project = limited.first }
        let labels = choices.count <= PlanPolicy.maxItems ? try PlanProjectLabels(projects: choices, display: .full) : nil
        let localTags = quadrant == nil ? [] : preferences.quadrantLocalTags ?? []
        var local = PlanForm(item, choices: items, catalogTags: localTags + tags, projectChoices: limited,
                             requiresProject: allowed != nil, projectLabels: labels)
        var tagIDs = [String]()
        if let tag = customer?.tagID { tagIDs.append(tag) }
        if let tagID, !tagIDs.contains(tagID) { tagIDs.append(tagID) }
        if preferences.group == .tag, selection.count == OmniWritePolicy.one, let id = selection.first,
           id != PlanProjection.unassigned, !tagIDs.contains(id) {
            // The tag strip can select a synthetic branch. It is a filter,
            // never a tag to assign or a reason to pick the first child.
            if !preferences.collapsed.contains(id) || !id.hasPrefix(PlanTagTree.treePrefix) {
                tagIDs.append(id)
            }
        }
        if let quadrant {
            guard seed == nil, filter.source != .markdown, let config = preferences.quadrantConfig,
                  let id = config.tagIDs[quadrant] else { throw OmniWritePolicy.invalidChoice }
            let current = try PlanQuadrantDirectory(items: items, preferences: preferences,
                                                     catalog: directory, filter: filter)
            _ = try current.checked(id)
            guard !tagIDs.contains(where: { config.managed.contains($0) && $0 != id }) else {
                throw Problem("当前标签筛选与新任务的象限冲突，请先清除筛选。")
            }
            if !tagIDs.contains(id) { tagIDs.append(id) }
            try directory?.checkLocalTagChanges(tagIDs)
        }
        for id in tagIDs {
            guard let tag = local.labels.first(where: { $0.id == id }) else { throw OmniWritePolicy.invalidChoice }
            if !local.item.tags.contains(where: { $0.id == id }) {
                guard local.item.tags.count < PlanPolicy.maxTags else { throw PlanPolicy.invalid }
                local.item.tags.append(tag)
            }
        }
        try Task.checkCancellation()
        let externalOnly = filter.source == .omniFocus || customer?.sources == .omni
        let preferExternal = preferOmni || externalOnly || (customer != nil && quadrant == nil) || ganttProjects == [Self.inbox]
        var draft = PlanCreationDraft(local: local, useOmni: preferExternal, clock: now)
        do {
            guard enabled, quadrant == nil || filter.source != .local else { throw ExtensionPreferences.unavailable }
            guard !pending else { throw OmniWritePolicy.pending }
            guard directory?.supportsWriting == true else { throw OmniWritePolicy.refresh }
            let remoteTags = Set(tags.map(\.id))
            guard tagIDs.allSatisfy(remoteTags.contains) else { throw OmniWritePolicy.invalidChoice }
            let target = OmniEditTarget.scheduled(project: item.project?.id, tag: tagIDs.first,
                planned: try PlanCreationDraft.instant(day, clock: now), folderID: filter.customer?.folderID,
                requireProject: allowed != nil, projectIDs: allowed)
            var remote = try OmniEditDraft(target: target, catalog: directory, items: items, version: version, work: work)
            remote.values.title = item.title
            remote.values.tagIDs = tagIDs
            draft.omni = remote
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            draft.unavailable = error.localizedDescription
        }
        PlanWorkflow.log.debug("Creation prepared, choices=\(limited.count), required=\(allowed != nil), external=\(draft.omni != nil)")
        return draft
    }
}

struct PlanCreationDraft {
    private static let localRepeatOnly = Problem("本机重复规则不能发送到 OmniFocus。请先将重复设为不重复。")
    var local: PlanForm
    var omni: OmniEditDraft?
    var useOmni: Bool
    var clock: Date
    var unavailable: String?

    static func instant(_ day: Date?, clock: Date, calendar: Calendar = PlanPolicy.calendar) throws -> Date? {
        guard let day else { return nil }
        try PlanPolicy.validateDate(day)
        try PlanPolicy.validateDate(clock)
        let time = calendar.dateComponents([.hour, .minute], from: clock)
        guard let hour = time.hour, let minute = time.minute,
              let value = calendar.date(bySettingHour: hour, minute: minute, second: .zero, of: day),
              calendar.isDate(value, inSameDayAs: day) else { throw PlanPolicy.invalid }
        try PlanPolicy.validateDate(value)
        return value
    }

    // Only fields shared by both editors cross the boundary. In particular a
    // local note, status, custom tags and project text never become write input.
    mutating func switchToOmni(_ form: PlanForm) throws {
        guard form.item.localRepeat == nil else { throw Self.localRepeatOnly }
        guard var remote = omni else { throw OmniWritePolicy.refresh }
        remote.values.title = form.item.title
        remote.values.due = form.item.due
        remote.values.planned = try Self.instant(form.item.planned, clock: clock)
        local = form
        omni = remote
        useOmni = true
    }

    mutating func switchToLocal(_ remote: OmniEditDraft?) {
        if let remote {
            omni = remote
            local.item.title = remote.values.title
            local.item.due = remote.values.due
            local.item.planned = remote.values.planned.map(PlanPolicy.calendar.startOfDay(for:))
            if let time = remote.values.planned { clock = time }
        }
        useOmni = false
    }
}
