import Foundation
import Combine
import IsleCore
import OSLog

enum OmniEditTarget: Identifiable {
    case create(project: String?)
    case today(project: String?, tag: String?, planned: Date)
    case scheduled(project: String?, tag: String?, planned: Date?, folderID: String?,
                   requireProject: Bool, projectIDs: Set<String>? = nil)
    case child(PlanItem)
    case sibling(PlanItem)
    case edit(PlanItem)

    var id: String {
        switch self {
        case .create, .today, .scheduled: "omni-new"
        case .child(let item): "omni-child-" + item.id.uuidString
        case .sibling(let item): "omni-sibling-" + item.id.uuidString
        case .edit(let item): "omni-edit-" + item.id.uuidString
        }
    }

    /// Keep the destination constraint on the draft, independent of picker
    /// state. A stale folder or partial selection must never expand to all.
    fileprivate func projectChoices(_ catalog: OmniCatalog) throws -> (projects: [PlanFacet], required: Bool) {
        guard case let .scheduled(_, _, _, folderID, required, selected) = self else {
            return (try catalog.projectFacets(), false)
        }
        if let selected {
            guard !selected.isEmpty, selected.count <= OmniCatalog.maxProjects,
                  selected.allSatisfy(TaskLinkPolicy.validID) else { throw OmniWritePolicy.invalidChoice }
        }
        var projects: [PlanFacet]
        if let folderID {
            guard TaskLinkPolicy.validID(folderID) else { throw OmniFolderIndex.unavailable }
            let index = try OmniFolderIndex(catalog: catalog)
            guard let members = try index.projectIDs(in: folderID) else { throw OmniFolderIndex.unavailable }
            projects = index.projects.filter { members.contains($0.id) }
        } else {
            projects = try catalog.projectFacets()
        }
        if let selected {
            projects = projects.filter { selected.contains($0.id) }
            guard projects.count == selected.count else { throw OmniWritePolicy.invalidChoice }
        }
        let mustChoose = required || folderID != nil || selected != nil
        guard !mustChoose || !projects.isEmpty else { throw OmniWritePolicy.emptyScope }
        OmniWritePolicy.log.debug("Scheduled task draft, projects=\(projects.count), required=\(mustChoose)")
        return (projects, mustChoose)
    }
}

extension OmniCatalog {
    var supportsWriting: Bool { tags != nil && plannedDates != nil && displayOnly != nil }
}

enum OmniWritePolicy {
    static let refresh = Problem("请先刷新 OmniFocus，获取最新的项目、标签和任务层级。")
    static let pending = Problem("上次写入尚未核对。请先刷新 OmniFocus 并检查原任务。")
    static let unavailable = Problem("这项任务已失联或已放弃，不能写回。")
    static let protectedTitle = Problem("原任务标题为空或已整理为单行，请在 OmniFocus 中修改原名后刷新。")
    static let parent = Problem("父任务不可用、与项目不符或会形成循环。")
    static let group = Problem("父任务和重复任务的完成状态请用计划中心的圆圈修改。移动任务组请在 OmniFocus 中操作。")
    static let moveSeries = Problem("涉及重复任务的层级调整请在 OmniFocus 中操作。")
    static let openChild = Problem("重复任务下只能新建未完成的普通子任务。")
    static let completedOnce = "本次重复已完成，已同步后续安排。"
    static let activeRule = Problem("只有未完成的任务可以更改重复规则。")
    static let unsupportedRule = Problem("此任务的重复规则无法安全修改。请刷新后核对，复杂规则请在 OmniFocus 中处理。")
    static let nestedRule = Problem("上级任务已经重复。请将这项任务放到不重复的父任务下，或直接使用上级的重复规则。")
    static let repeatingChild = Problem("下级任务已有独立重复规则，不能再设置上级重复。")
    static let invalidChoice = Problem("所选项目或标签已变化，请刷新后重试。")
    static let emptyScope = Problem("当前范围内没有可选的 OmniFocus 项目。")
    static let missingProject = Problem("请选择当前范围内的项目。")
    static let noChange = Problem("没有需要同步的更改。")
    static let busy = Problem("已有一条任务正在写回。")
    static let reconcile = "OmniFocus 已返回成功，但本机未能核对新状态。请刷新并检查原任务，勿重复提交。"
    static let verify = "任务已提交，结果尚未确认。请刷新并核对原任务，勿重复提交。"
    static let log = Logger(subsystem: Policy.subsystem, category: "omnifocus-writeback")
    static let one = 1
}

/// This draft is separate from PlanForm. In particular a local scheduling
/// override is not evidence that the user changed the external planned date.
struct OmniEditDraft {
    private typealias Rule = OmniWritePolicy
    let version: UUID
    let id: String?
    let before: OmniTaskValues?
    var values: OmniTaskValues
    var ganttMove: GanttMove?
    var routineRevision: Int64?
    private let execution: ExecutionScope?
    var reviewCreation: ReviewCreation?
    var ganttRescheduleMode: OmniRescheduleMode = .planOnly
    let projects: [PlanFacet]
    let requiresProject: Bool
    let projectLabels: [String: String]
    let tags: [PlanFacet]
    let hasChildren: Bool
    let hasRepeatingDescendant: Bool
    let isRepeating: Bool
    let isHistorical: Bool
    let localDayDiffers: Bool
    private let catalog: OmniCatalog
    private let tasks: [String: PlanItem]
    private let parentIDs: Set<String>
    private let schedules: OmniPlanSchedules

    init(target: OmniEditTarget, catalog: OmniCatalog?, items: [PlanItem], version: UUID,
         work: PlanWorkScope.Resolution? = nil, execution: ExecutionScope? = nil) throws {
        self.execution = execution
        guard let catalog, catalog.supportsWriting, let tags = catalog.tags else { throw Rule.refresh }
        try catalog.validate(items: items)
        self.schedules = try OmniPlanSchedules(validated: catalog, items: items, remoteOnly: true)
        self.catalog = catalog
        self.version = version
        self.tags = tags
        var choices = try target.projectChoices(catalog)
        if let work, work.active {
            guard !work.unavailable else { throw PlanWorkScope.unavailable }
            choices.projects.removeAll { !work.allowsProject($0.id) }
            choices.required = choices.required || !work.allowsProject(nil)
            guard !choices.required || !choices.projects.isEmpty else { throw Rule.emptyScope }
        }
        if let execution {
            choices.projects.removeAll { !execution.allows($0.id) }
            choices.required = choices.required || !execution.inbox
            guard !choices.required || !choices.projects.isEmpty else { throw Rule.emptyScope }
        }
        self.projects = choices.projects
        self.requiresProject = choices.required
        // An ID may share its full path with a project outside this sheet.
        // Disambiguate against the directory before narrowing the picker.
        if choices.projects.count < catalog.projects.count {
            let directory = try OmniFacetList(catalog.projectFacets())
            let eligible = Set(choices.projects.map(\.id))
            projectLabels = Dictionary(uniqueKeysWithValues: directory.entries.compactMap {
                eligible.contains($0.id) ? ($0.id, $0.label) : nil
            })
        } else {
            projectLabels = [:]
        }
        var tasks = [String: PlanItem]()
        for item in items where item.origin == .omniFocus && !item.missing {
            guard let remote = item.remoteID, tasks.updateValue(item, forKey: remote) == nil else {
                throw PlanArchivePolicy.invalidSync
            }
        }
        self.tasks = tasks
        let access = OmniCompletionAccess(enabled: true, catalog: catalog)
        var values = OmniTaskValues(title: "", projectID: nil, parentID: nil, tagIDs: [],
                                    planned: nil, due: nil, completed: false)
        var existing: String?
        var overridden = false
        switch target {
        case .create(let project):
            values.projectID = project
        case .today(let project, let tag, let date):
            values.projectID = project
            values.tagIDs = tag.map { [$0] } ?? []
            values.planned = date
        case .scheduled(let project, let tag, let date, _, _, _):
            values.projectID = project
            values.tagIDs = tag.map { [$0] } ?? []
            values.planned = date
        case .child(let parent):
            guard let remote = parent.remoteID, tasks[remote] == parent,
                  !access.isHistorical(remote),
                  parent.status == .todo || parent.status == .doing else { throw Rule.parent }
            values.parentID = remote
            values.projectID = parent.project?.id
        case .sibling(let item):
            guard let remote = item.remoteID, tasks[remote] == item, item.status != .cancelled,
                  !access.isHistorical(remote), catalog.displayOnly?.contains(remote) == false
            else { throw Rule.unavailable }
            values.parentID = catalog.parents[remote]
            values.projectID = item.project?.id
            values.planned = catalog.plannedDates?[remote]
        case .edit(let item):
            guard let remote = item.remoteID, tasks[remote] == item, item.status != .cancelled else { throw Rule.unavailable }
            guard catalog.displayOnly?.contains(remote) != true else { throw Rule.protectedTitle }
            existing = remote
            overridden = item.planned != item.remotePlan
            values = OmniTaskValues(title: item.title, projectID: item.project?.id, parentID: catalog.parents[remote],
                                    tagIDs: item.tags.map(\.id), planned: catalog.plannedDates?[remote],
                                    due: item.due, completed: item.status == .done,
                                    recurrence: catalog.completionStates?[remote]?.recurrence,
                                    estimatedMinutes: catalog.taskMeta?[remote]?.estimatedMinutes,
                                    flagged: catalog.taskMeta?[remote]?.flagged)
        }
        if existing == nil {
            if let project = values.projectID {
                guard TaskLinkPolicy.validID(project), projects.contains(where: { $0.id == project }) else {
                    throw Rule.invalidChoice
                }
            }
            if let tag = values.tagIDs.first {
                guard TaskLinkPolicy.validID(tag), tags.contains(where: { $0.id == tag }) else {
                    throw Rule.invalidChoice
                }
            }
            if let planned = values.planned {
                try PlanPolicy.validateDate(planned)
                guard let minute = PlanPolicy.calendar.dateInterval(of: .minute, for: planned) else {
                    throw PlanPolicy.invalid
                }
                values.planned = minute.start
            }
        }
        self.id = existing
        isRepeating = existing.map(access.belongsToSeries) ?? false
        isHistorical = existing.map(access.isHistorical) ?? false
        self.before = existing == nil ? nil : values
        self.values = values
        self.localDayDiffers = overridden
        let group = existing.map { catalog.parents.values.contains($0) } ?? false
        self.hasChildren = group
        if group, let existing {
            hasRepeatingDescendant = catalog.descendantEdges(of: existing).keys.contains {
                catalog.completionStates?[$0]?.repeating == true && !access.isHistorical($0)
            }
        } else {
            hasRepeatingDescendant = false
        }
        var allowed = Set<String>()
        for key in catalog.taskIDs {
            guard catalog.displayOnly?.contains(key) == false, !access.isHistorical(key), let candidate = tasks[key],
                  candidate.status == .todo || candidate.status == .doing else { continue }
            var ancestor: String? = key
            var depth = Int.zero
            while let next = ancestor, next != existing, depth < PlanPolicy.maxDepth {
                guard let upper = tasks[next], upper.status == .todo || upper.status == .doing else { break }
                depth += Rule.one
                ancestor = catalog.parents[next]
            }
            if ancestor == nil && depth < PlanPolicy.maxDepth { allowed.insert(key) }
        }
        self.parentIDs = allowed
        if existing == nil, let parent = values.parentID, !allowed.contains(parent) { throw Rule.parent }
    }

    var parentTitle: String? { values.parentID.flatMap { tasks[$0]?.title } }
    var needsProjectSelection: Bool { requiresProject && values.projectID == nil }

    // Follow the current selection, even when the user moves a child. Keep the
    // preview out of both the optimistic conflict check and the write payload.
    var inheritedSchedule: OmniPlanSchedule? {
        guard values.planned == nil, let parent = values.parentID,
              before?.parentID == parent || parentIDs.contains(parent),
              let task = tasks[parent], task.status.countsAsWork, task.project?.id == values.projectID else { return nil }
        return schedules[remoteID: parent]?.following
    }

    func parentContext(for id: String) -> String? {
        catalog.parents[id].flatMap { tasks[$0]?.title }
    }

    var changed: Bool { before.map { !$0.matches(values) } ?? !values.title.clean.isEmpty }
    var recurrenceChanged: Bool { before?.recurrence != values.recurrence }
    var inheritsRecurrence: Bool {
        // The draft only accepts a validated, acyclic catalog. Walk the
        // selected parent, which may differ from the original one.
        var parent = values.parentID
        while let id = parent {
            if catalog.completionStates?[id]?.repeating == true { return true }
            parent = catalog.parents[id]
        }
        return false
    }
    var canEditRecurrence: Bool {
        guard !isHistorical, before?.completed != true else { return false }
        guard let id else { return true }
        guard let state = catalog.completionStates?[id] else { return false }
        return !state.repeating || state.recurrence != nil
    }

    mutating func selectProject(_ id: String?) {
        if id != values.projectID {
            values.projectID = id
            values.parentID = nil
        }
    }

    func parentOptions(query: String) throws -> [PlanItem] {
        try PlanPolicy.checkInput(query, "父任务搜索词", limit: PlannerLayout.filterLimit)
        guard !needsProjectSelection else { return [] }
        if let project = values.projectID, !projects.contains(where: { $0.id == project }) { throw Rule.invalidChoice }
        let term = query.clean
        return catalog.taskIDs.compactMap { id in
            guard parentIDs.contains(id), let task = tasks[id], task.project?.id == values.projectID,
                  term.isEmpty || task.title.localizedCaseInsensitiveContains(term) else { return nil }
            return task
        }
    }

    /// Indentation may change before the title exists. Check the placement
    /// against this draft's validated graph, just as at final submission.
    func checkParent() throws {
        if let parent = values.parentID {
            guard let item = tasks[parent], item.project?.id == values.projectID,
                  before?.parentID == parent || parentIDs.contains(parent) else { throw Rule.parent }
        }
    }

    mutating func applySchedule(_ match: NaturalDateMatch, now: Date = .now) throws {
        guard match.hasStructuredFields else { throw PlanPolicy.invalid }
        var next = values
        next.title = match.cleanedTitle
        if match.plannedDay != nil || match.plannedClock != nil {
            let day = match.plannedDay ?? next.planned ?? now
            let calendar = PlanPolicy.calendar
            let existing = next.planned.map {
                PlanClock(hour: calendar.component(.hour, from: $0), minute: calendar.component(.minute, from: $0))
            }
            if let clock = match.plannedClock ?? existing {
                guard let instant = clock.exactDate(on: day) else { throw PlanCapacitySettings.invalid }
                next.planned = instant
            } else {
                next.planned = calendar.startOfDay(for: day)
            }
        }
        if let minutes = match.estimatedMinutes { next.estimatedMinutes = minutes }
        try next.validate()
        values = next
    }

    func selectingTag(_ next: [String], replacing previous: [String]) -> [String] {
        catalog.selectingTag(next, replacing: previous)
    }

    func change(direct: Bool = false) throws -> OmniTaskChange {
        guard !isHistorical else { throw OmniCompletionAccess.history }
        guard !needsProjectSelection else { throw Rule.missingProject }
        guard changed else { throw Rule.noChange }
        if recurrenceChanged {
            guard canEditRecurrence else { throw Rule.unsupportedRule }
            if values.recurrence != nil && hasRepeatingDescendant { throw Rule.repeatingChild }
            if values.recurrence != nil && inheritsRecurrence {
                throw Rule.nestedRule
            }
        }
        var change = OmniTaskChange(id: id, before: before, after: values, note: nil)
        change.reviewCreation = reviewCreation
        if let execution {
            guard !direct, !hasChildren, !isRepeating, !inheritsRecurrence,
                  id == nil || routineRevision != nil else { throw OmniAction.restricted }
            change.execution = try execution.route(from: before, to: values)
        }
        if let routineRevision {
            guard !direct, !hasChildren, !isRepeating, !inheritsRecurrence, let id,
                  catalog.completionStates?[id]?.modified == routineRevision else { throw PlanArchivePolicy.stale }
            change.expectedModified = routineRevision
        }
        if let move = ganttMove {
            guard !direct, let id, id == move.item.remoteID, version == move.version,
                  !hasChildren, !isRepeating, let state = catalog.completionStates?[id] else {
                throw PlanArchivePolicy.stale
            }
            switch ganttRescheduleMode {
            case .planOnly:
                guard let date = values.planned, try move.remoteDate(day: date) == date else {
                    throw PlanArchivePolicy.stale
                }
            case .dueOnly:
                guard let due = values.due, try move.remoteDueDate(day: due) == due else {
                    throw PlanArchivePolicy.stale
                }
            case .shiftBoth:
                guard let date = values.planned, let due = values.due else { throw PlanArchivePolicy.stale }
                let shifted = try move.remoteShiftBoth(day: date)
                guard shifted.planned == date && shifted.due == due else { throw PlanArchivePolicy.stale }
            }
            change.reschedule = state
            change.rescheduleMode = ganttRescheduleMode
        }
        if direct, let id, let state = catalog.completionStates?[id] {
            change.completion = OmniCompletionIntent(id: id, catalog: catalog, state: state)
        }
        try change.validate()
        if let project = values.projectID, !projects.contains(where: { $0.id == project }) { throw Rule.invalidChoice }
        guard Set(values.tagIDs).isSubset(of: Set(tags.map(\.id))) else { throw Rule.invalidChoice }
        if Set(before?.tagIDs ?? []) != Set(values.tagIDs) {
            try catalog.checkTagSelection(values.tagIDs)
        }
        if let before {
            if before.projectID != values.projectID || before.parentID != values.parentID {
                if hasChildren { throw Rule.group }
                if isRepeating || inheritsRecurrence { throw Rule.moveSeries }
            }
            if (hasChildren || isRepeating) && before.completed != values.completed && change.completion == nil {
                throw Rule.group
            }
        } else if values.completed && inheritsRecurrence { throw Rule.openChild }
        try checkParent()
        return change
    }
}

extension OmniTaskValues {
    func matches(_ other: Self, compareRecurrence: Bool = true) -> Bool {
        func sameInstant(_ a: Date?, _ b: Date?) -> Bool {
            guard let a, let b else { return a == b }
            return a.timeIntervalSince1970.rounded(.down) == b.timeIntervalSince1970.rounded(.down)
        }
        return title == other.title && parentID == other.parentID && projectID == other.projectID &&
            Set(tagIDs) == Set(other.tagIDs) && completed == other.completed &&
            estimatedMinutes == other.estimatedMinutes && (flagged ?? false) == (other.flagged ?? false) &&
            (!compareRecurrence || recurrence == other.recurrence) &&
            sameInstant(planned, other.planned) && sameInstant(due, other.due)
    }
}

private extension OmniTaskChange {
    /// A move or tag assignment may have been accepted before another client
    /// changed the destination. Matching IDs alone no longer prove the edit.
    func verifyPlacement(_ snapshot: OmniSnapshot, receipt: String, previous: OmniCatalog?) throws {
        let current = snapshot.catalog
        if Set(before?.tagIDs ?? []) != Set(after.tagIDs) {
            try current.checkTagSelection(after.tagIDs)
            if !after.tagIDs.isEmpty {
                guard previous?.mutuallyExclusiveTagIDs == nil || current.mutuallyExclusiveTagIDs != nil,
                      previous?.droppedTagIDs == nil || current.droppedTagIDs != nil else { throw OmniSafety.unknown }
            }
        }
        // A repeating task keeps its ID when the receipt names a completed copy.
        // Compare the source with its own previous revision before merging either row.
        if let id, let baseline = previous?.completionStates?[id]?.modified {
            guard let observed = current.completionStates?[id]?.modified, observed >= baseline
            else { throw OmniSafety.unknown }
        }
        guard let before, before.projectID != after.projectID || before.parentID != after.parentID else { return }
        if execution == nil { try verifyExecution(snapshot, receipt: receipt) }
        if let parent = after.parentID {
            // An open child may have inherited a closure from a higher group.
            // The validated catalog bounds the walk and rejects cycles.
            let closed = Set(snapshot.items.lazy.filter { $0.status != .open }.map(\.id))
            var ancestor: String? = parent
            while let key = ancestor {
                guard !closed.contains(key) else { throw OmniSafety.unknown }
                ancestor = current.parents[key]
            }
        }
        let access = OmniCompletionAccess(enabled: true, catalog: current)
        guard !current.parents.values.contains(receipt), !access.isHistorical(receipt),
              previous?.completionStates == nil || current.completionStates != nil,
              current.completionStates?[receipt]?.repeating != true || after.recurrence != nil,
              after.parentID.map({ !access.belongsToSeries($0) }) ?? true else { throw OmniSafety.unknown }
        if let destination = after.projectID {
            guard let project = current.projects.first(where: { $0.id == destination }),
                  project.repeating != true, project.status != .done, project.status != .dropped else {
                throw OmniSafety.unknown
            }
        }
    }
}

/// One explicit mutation, followed by a verified read. Neither a lost
/// receipt nor a failed read is grounds to submit a second mutation.
@MainActor
final class OmniWriteback: ObservableObject {
    private typealias Rule = OmniWritePolicy
    enum Outcome {
        case saved(PlanItem)
        case needsRefresh(String)
    }
    @Published private(set) var busy = false
    @Published private(set) var pendingCompletion: UUID?

    /// The status button authorizes only this transition. Build from the remote
    /// baseline so local schedule overrides and notes never enter the mutation.
    func toggleCompletion(_ item: PlanItem, store: PlanStore, preferences: () -> ExtensionPreferences,
                          sync: OmniRefreshController, writer: OmniTaskWriter, reader: OmniPlanReader,
                          links: () throws -> [TaskLink]) async throws -> Outcome {
        guard !busy else { throw Rule.busy }
        let access = OmniCompletionAccess(enabled: OmniPlanSync.Trigger.manual.permitted(preferences()),
                                          catalog: store.catalog, pending: pendingCompletion,
                                          requiresRefresh: sync.requiresRefresh, items: store.items)
        if let problem = access.restriction(item) { throw problem }
        pendingCompletion = item.id
        defer { pendingCompletion = nil }
        var draft = try OmniEditDraft(target: .edit(item), catalog: store.catalog, items: store.items,
                                      version: store.generation)
        draft.values.completed.toggle()
        Rule.log.info("Direct completion requested, completed \(draft.values.completed, privacy: .public)")
        return try await apply(draft, store: store, sync: sync, preferences: preferences,
                               writer: writer, reader: reader, links: links, direct: true)
    }

    func apply(_ draft: OmniEditDraft, store: PlanStore, sync: OmniRefreshController,
               preferences: () -> ExtensionPreferences,
               writer: OmniTaskWriter, reader: OmniPlanReader,
               validateReadback: ((OmniSnapshot, String) throws -> Void)? = nil, links: () throws -> [TaskLink],
               direct: Bool = false, sop: SOPDispatch? = nil) async throws -> Outcome {
        guard !busy else { throw Rule.busy }
        let access = preferences()
        guard OmniPlanSync.Trigger.manual.permitted(access) else { throw ExtensionPreferences.unavailable }
        try Task.checkCancellation()
        try store.checkRevision(draft.version)
        var change = try draft.change(direct: direct)
        change.sop = sop?.target
        try change.sop?.validate(change)
        let checkGrowth: (@Sendable () throws -> Void)?
        if change.id == nil || change.completion?.state.repeating == true {
            let additional = Rule.one + (change.completion?.descendants.count ?? .zero)
            let checkLinks = try store.checkCreationCapacity(remote: true, additional: additional)
            let checkPlan = store.reviewRevisionCheck()
            checkGrowth = {
                try checkPlan()
                try checkLinks()
            }
        } else {
            checkGrowth = nil
        }
        let operation: OmniSyncRecovery.Operation = change.id == nil ? .creation : (direct ? .completion : .edit)
        let target = change.id.flatMap { id in store.items.first { $0.remoteID == id } }
        try sync.beginWrite(direct ? .completion : .editor, operation: operation,
                            items: target.map { [$0] } ?? [], store: store)
        defer {
            busy = false
            sync.endWrite()
        }
        try sop?.reserve()
        busy = true
        let outcome = try await writeAndVerify(change, version: draft.version, store: store,
                                               access: access, permit: sync.permit, preferences: preferences, writer: writer,
                                               reader: reader, validateReadback: validateReadback, links: links, sop: sop,
                                               checkGrowth: checkGrowth)
        // Record uncertainty immediately, even if the editor has not closed.
        sync.wroteTask(outcome)
        return outcome
    }

    private func writeAndVerify(_ change: OmniTaskChange, version: UUID, store: PlanStore,
                                access: ExtensionPreferences, permit: OmniAutomation.Permit,
                                preferences: () -> ExtensionPreferences,
                                writer: OmniTaskWriter, reader: OmniPlanReader,
                                validateReadback: ((OmniSnapshot, String) throws -> Void)?,
                                links: () throws -> [TaskLink], sop: SOPDispatch?,
                                checkGrowth: (@Sendable () throws -> Void)?) async throws -> Outcome {
        let previousReceipts = change.id == nil ? Set(store.taskLinks.items.compactMap(\.remoteID)) : []
        let receipt: TaskReceipt
        do {
            receipt = try await permit.scoped {
                let reservation = sop?.reservationCheck()
                guard reservation != nil || checkGrowth != nil else { return try await writer.write(change) }
                // Pin the inputs for this mutation only. Read-back merges
                // actual host records, including receipts counted above.
                return try await OmniAutomation.checkingBeforeDispatch({
                    try reservation?()
                    try checkGrowth?()
                }) {
                    try await writer.write(change)
                }
            }
        } catch let failure as TaskNotCreated {
            try sop?.reject(failure)
            throw failure
        } catch {
            Rule.log.error("Unconfirmed remote mutation. Manual verification required")
            return .needsRefresh(Rule.verify)
        }
        do {
            guard change.id == receipt.id || !store.items.contains(where: { $0.remoteID == receipt.id }) else {
                throw PlanArchivePolicy.invalidSync
            }
            if change.id == nil {
                guard !previousReceipts.contains(receipt.id),
                      !store.taskLinks.items.contains(where: { $0.remoteID == receipt.id }) else {
                    throw PlanArchivePolicy.invalidSync
                }
            }
            try sop?.record(receipt.id)
            // Preserve a new SOP receipt even when a concurrent change
            // requires a separate reconciliation instead of this read-back.
            if change.id == nil { try checkGrowth?() }
            guard permit.current, preferences() == access else { throw ExtensionPreferences.unavailable }
            try store.checkRevision(version)
            _ = try await OmniPlanSync.run(.manual, store: store, preferences: preferences, reader: reader,
                                           verifyingWrite: true, permit: permit, validateReadback: { snapshot in
                guard snapshot.catalog.taskIDs.contains(receipt.id) else { throw Rule.unavailable }
                try change.verifyPlacement(snapshot, receipt: receipt.id, previous: store.catalog)
                // Additional checks run before merging, inside the same write
                // reservation. They cannot replace standard verification.
                try validateReadback?(snapshot, receipt.id)
                try sop?.validateReadback(snapshot)
                if let execution = change.execution {
                    try execution.verify(snapshot.catalog)
                    try change.reviewCreation?.verify(snapshot, created: receipt.id)
                    try change.verifyExecution(snapshot, receipt: receipt.id)
                    guard let state = snapshot.catalog.completionStates?[receipt.id], !state.repeating, !state.past,
                          !snapshot.catalog.parents.values.contains(receipt.id),
                          !OmniCompletionAccess(enabled: true, catalog: snapshot.catalog).belongsToSeries(receipt.id)
                    else { throw OmniSafety.unknown }
                }
            }, links: links)
            guard let item = store.items.first(where: { $0.remoteID == receipt.id && !$0.missing }) else {
                throw Rule.unavailable
            }
            let verified = try OmniEditDraft(target: .edit(item), catalog: store.catalog, items: store.items,
                                             version: store.generation)
            guard verified.values.matches(change.after, compareRecurrence: change.completion == nil),
                  (change.before?.estimatedMinutes == change.after.estimatedMinutes &&
                   change.before?.flagged == change.after.flagged) || store.catalog?.taskMeta?[receipt.id] != nil else {
                throw PlanArchivePolicy.stale
            }
            if change.reschedule != nil {
                guard !verified.hasChildren, !verified.isRepeating, !verified.isHistorical,
                      store.catalog?.completionStates?[receipt.id] != nil else { throw PlanArchivePolicy.stale }
                // A deadline-only edit intentionally preserves a local override or no plan.
                if change.rescheduleMode != .dueOnly {
                    guard !verified.localDayDiffers, let date = change.after.planned,
                          item.planned == PlanPolicy.calendar.startOfDay(for: date) else { throw PlanArchivePolicy.stale }
                }
            }
            // A nil decoded rule can also mean an unsupported remote pattern.
            // A removal succeeds only if the source no longer repeats at all.
            if change.changesRecurrence {
                guard let state = store.catalog?.completionStates?[receipt.id],
                      !state.past, state.repeating == (change.after.recurrence != nil),
                      state.recurrence == change.after.recurrence else { throw PlanArchivePolicy.stale }
            }
            if let intent = change.completion, let original = change.id {
                try intent.verify(source: original, result: receipt.id, completed: change.after.completed, store: store)
            }
            try sop?.confirm(item)
            Rule.log.info("Confirmed write and read-back")
            return .saved(item)
        } catch {
            Rule.log.error("Remote receipt confirmed, local reconciliation failed")
            return .needsRefresh(Rule.reconcile)
        }
    }
}
