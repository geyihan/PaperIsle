import Foundation
import IsleCore

/// A transient row is never a PlanItem in the store. Only a confirmed,
/// validated row receives a persistent identity and contributes to statistics.
struct InlineTaskDraft {
    private enum Rule {
        static let name = "任务名称"
        static let note = "计划备注"
        static let level = 1
        static let cannotMove = Problem("没有可用的上级任务。")
        static let localNote = Problem("本机备注不会写入 OmniFocus。请先移除备注，或保存到本机。")
    }

    let version: UUID
    let day: Date?
    let anchor: UUID?
    private(set) var path: [PlanItem]
    private(set) var depth: Int
    private(set) var local: PlanForm?
    private(set) var external: OmniEditDraft?
    private(set) var useOmni: Bool
    private(set) var ignoredFragments: Set<String> = []
    private(set) var manualSchedule = false
    private(set) var manualEstimate = false
    var title = "" {
        didSet {
            if !ignoredFragments.isEmpty {
                ignoredFragments = ignoredFragments.filter { title.contains($0) }
            }
        }
    }
    var note = ""
    var planned: Date?
    var plannedClock: PlanClock? = nil
    var estimatedMinutes: Int? = nil
    var due: Date?
    var tagIDs: [String]
    var origin: PlanOrigin { useOmni ? .omniFocus : .local }
    var parent: PlanItem? { depth > .zero ? path[depth - Rule.level] : nil }
    var canSwitch: Bool { anchor == nil && depth == .zero && external != nil && local != nil }
    var canOutdent: Bool { depth > .zero }
    var canIndent: Bool {
        depth < path.count && depth < PlanPolicy.maxDepth - Rule.level &&
            LocalTaskTree.canAddChild(to: path[depth])
    }
    var projects: [PlanFacet] { useOmni ? external?.projects ?? [] : local?.projects ?? [] }
    var tags: [PlanFacet] { useOmni ? external?.tags ?? [] : local?.labels ?? [] }
    var projectID: String? { useOmni ? external?.values.projectID : local?.item.project?.id }
    var required: Bool { useOmni ? external?.requiresProject == true : local?.requiresProject == true }
    var editableProject: Bool { anchor == nil && depth == .zero && (!projects.isEmpty || required) }
    var projectLabel: String {
        guard let project = projects.first(where: { $0.id == projectID }) else {
            if required { return PlanCreationUI.selectProject }
            return useOmni ? OmniSyncUI.inbox : PlanPolicy.unknown
        }
        if useOmni {
            return OmniFacetList.projectLabel(project.id, in: projects, required: required,
                                              labels: external?.projectLabels ?? [:])
        }
        return local?.projectLabels?.fullLabel(for: project) ?? project.fullName
    }

    init(request: PlanCreationRequest, resolved: PlanCreationDraft) throws {
        guard request.seed == nil, request.insertion == nil else { throw PlanPolicy.invalid }
        if resolved.useOmni && resolved.omni == nil {
            throw Problem(resolved.unavailable ?? PlanCreationUI.unavailable)
        }
        guard resolved.local.item.origin == .local, resolved.local.item.localParentID == nil,
              resolved.omni?.values.parentID == nil, resolved.omni?.id == nil,
              resolved.omni.map({ $0.version == request.version }) ?? true else { throw PlanArchivePolicy.stale }
        version = request.version
        day = request.day
        anchor = nil
        path = []
        depth = .zero
        local = resolved.local
        external = resolved.omni
        useOmni = resolved.useOmni
        planned = resolved.useOmni ? resolved.omni?.values.planned : resolved.local.item.planned
        tagIDs = resolved.useOmni ? resolved.omni?.values.tagIDs ?? [] : resolved.local.item.tags.map(\.id)
    }

    init(anchor item: PlanItem, kind: PlanInsertion, version: UUID, items: [PlanItem],
         catalog: OmniCatalog?, local: PlanForm?, external: OmniEditDraft?) throws {
        guard items.count < PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        guard items.contains(item), !item.missing else { throw PlanArchivePolicy.stale }
        let chain = try Self.ancestry(of: item, items: items, catalog: catalog)
        self.version = version
        self.anchor = item.id
        day = item.planned
        path = chain
        depth = kind == .child ? chain.count : chain.count - Rule.level
        self.local = local
        self.external = external
        useOmni = item.origin == .omniFocus
        planned = useOmni ? external?.values.planned : local?.item.planned
        tagIDs = useOmni ? external?.values.tagIDs ?? [] : local?.item.tags.map(\.id) ?? []
        guard projectID == item.project?.id, depth < PlanPolicy.maxDepth,
              parent.map({ LocalTaskTree.canAddChild(to: $0) }) ?? true else { throw Rule.cannotMove }
        switch item.origin {
        case .local:
            guard external == nil, let local, local.item.origin == .local,
                  local.item.localParentID == parent?.id else { throw PlanArchivePolicy.stale }
        case .omniFocus:
            guard local == nil, let external, external.id == nil, external.version == version,
                  external.values.parentID == parent?.remoteID else { throw PlanArchivePolicy.stale }
        case .markdown: throw PlanPolicy.invalid
        }
    }

    private static func ancestry(of item: PlanItem, items: [PlanItem], catalog: OmniCatalog?) throws -> [PlanItem] {
        let tree = try OmniTaskTree(catalog: item.origin == .omniFocus ? catalog : nil, items: items)
        var chain = [item]
        while let last = chain.last, let parent = tree.parent(of: last) {
            guard parent.origin == item.origin, parent.project?.id == item.project?.id,
                  chain.count < PlanPolicy.maxDepth else { throw PlanArchivePolicy.invalidSync }
            chain.append(parent)
        }
        return chain.reversed()
    }

    /// In filtered lists the visible indentation can differ from the real
    /// lineage. Match the anchor visually, but use only the verified full path.
    func displayedDepth(below visibleDepth: Int) -> Int {
        guard anchor != nil else { return depth }
        return max(.zero, visibleDepth + Rule.level + depth - path.count)
    }

    // Tab in a brand new top-level row can use the preceding visible branch.
    // Do not guess a new destination from a different project or task source.
    func permitsPrevious(_ item: PlanItem?) -> Bool {
        guard anchor == nil, depth == .zero, path.isEmpty, let item,
              item.origin == origin, item.project?.id == projectID, !item.missing,
              LocalTaskTree.canAddChild(to: item) else { return false }
        if useOmni { return item.remoteID != nil }
        return item.localParentID == nil
    }

    mutating func move(inward: Bool, previous: PlanItem? = nil) throws {
        if inward, let previous, permitsPrevious(previous) {
            var copy = self
            copy.path = [previous]
            try copy.move(inward: true)
            self = copy
            return
        }
        guard inward ? canIndent : canOutdent else { throw Rule.cannotMove }
        let next = depth + (inward ? Rule.level : -Rule.level)
        let target = next == .zero ? nil : path[next - Rule.level]
        if let target {
            guard target.origin == origin, target.project?.id == projectID,
                  LocalTaskTree.canAddChild(to: target) else { throw Rule.cannotMove }
        }
        if let remote = external, useOmni {
            external = try InlineOmniWrite.moving(remote, under: target?.remoteID)
        } else {
            local?.item.localParentID = target?.id
        }
        depth = next
        if anchor == nil && depth == .zero { path = [] }
    }

    mutating func chooseProject(_ id: String?) throws {
        guard editableProject, !required || id != nil else { throw OmniWritePolicy.invalidChoice }
        let selected = projects.first(where: { $0.id == id })
        guard id == nil || selected != nil else { throw OmniWritePolicy.invalidChoice }
        if useOmni { external?.values.projectID = id }
        else {
            local?.item.project = selected
            local?.project = selected?.fullName ?? ""
        }
    }

    mutating func switchOrigin(now: Date = .now) throws {
        guard canSwitch, let local, let external else { throw PlanPolicy.invalid }
        guard note.isEmpty else { throw Rule.localNote }
        if useOmni {
            self.external?.values.planned = planned
            plannedClock = planned.flatMap { PlanClock(date: $0) }
            planned = planned.map(PlanPolicy.calendar.startOfDay(for:))
            self.external?.values.tagIDs = tagIDs
            tagIDs = local.item.tags.map(\.id)
        } else {
            let chosen = try selectedTags()
            if let day = planned, let plannedClock {
                guard let exact = plannedClock.exactDate(on: day) else { throw PlanCapacitySettings.invalid }
                planned = exact
            } else {
                planned = try PlanCreationDraft.instant(planned, clock: external.values.planned ?? now)
            }
            plannedClock = nil
            self.local?.item.tags = chosen
            tagIDs = external.values.tagIDs
        }
        useOmni.toggle()
    }

    private func selectedTags() throws -> [PlanFacet] {
        let wanted = Set(tagIDs)
        guard tagIDs.count <= PlanPolicy.maxTags, wanted.count == tagIDs.count else { throw PlanPolicy.invalid }
        let selected = tags.filter { wanted.contains($0.id) }
        guard selected.count == wanted.count else { throw OmniWritePolicy.invalidChoice }
        return selected
    }

    mutating func ignore(_ match: NaturalDateMatch) {
        ignoredFragments.formUnion(match.matchedFragments)
    }

    mutating func setSchedule(_ value: Date?) {
        manualSchedule = true
        planned = value
        // A remote picker already supplies the entire instant, including the clock.
        if useOmni || value == nil { plannedClock = nil }
    }

    mutating func setEstimate(_ value: Int?) {
        manualEstimate = true
        estimatedMinutes = value
    }

    func suggestion(at now: Date = .now) -> NaturalDateMatch? {
        NaturalDateParser.parse(title, referenceDate: now, ignoring: ignoredFragments)
    }

    func conflicts(with match: NaturalDateMatch) -> Bool {
        (manualSchedule && (match.plannedDay != nil || match.plannedClock != nil)) ||
        ((manualEstimate || estimatedMinutes != nil) && match.estimatedMinutes != nil)
    }

    /// The row remains unchanged until the validated write succeeds, even on a retry.
    func submitting(at now: Date = .now) throws -> Self {
        var copy = self
        if let match = suggestion(at: now), match.hasStructuredFields,
           !match.requiresConfirmation, !conflicts(with: match) {
            try copy.apply(match, now: now)
        }
        return copy
    }

    mutating func apply(_ match: NaturalDateMatch, now: Date = .now) throws {
        guard match.hasStructuredFields else { throw PlanPolicy.invalid }
        var copy = self
        if match.plannedDay != nil || match.plannedClock != nil {
            let day = match.plannedDay ?? planned ?? now
            let clock = match.plannedClock ?? plannedClock ?? (useOmni ? planned.flatMap { PlanClock(date: $0) } : nil)
            try PlanPolicy.validateDate(day)
            if let clock {
                guard let instant = clock.exactDate(on: day) else { throw PlanCapacitySettings.invalid }
                copy.planned = useOmni ? instant : PlanPolicy.calendar.startOfDay(for: day)
                copy.plannedClock = useOmni ? nil : clock
            } else {
                copy.planned = PlanPolicy.calendar.startOfDay(for: day)
                copy.plannedClock = nil
            }
            copy.manualSchedule = true
        }
        if let estimate = match.estimatedMinutes {
            guard PlanCapacitySettings.estimatedRange.contains(estimate) else { throw PlanCapacitySettings.invalid }
            copy.setEstimate(estimate)
        }
        copy.title = match.cleanedTitle
        self = copy
    }

    private func validateFields() throws {
        try PlanPolicy.checkInput(title, Rule.name, limit: PlanPolicy.maxTitle)
        try PlanPolicy.check(title.clean, Rule.name, limit: PlanPolicy.maxTitle)
        try PlanPolicy.validateDate(planned)
        try PlanPolicy.validateDate(due)
        guard !required || projectID != nil else { throw OmniWritePolicy.missingProject }
    }

    func checkedLocal() throws -> PlanItem {
        guard !useOmni, var form = local, form.item.localParentID == parent?.id else { throw PlanPolicy.invalid }
        try validateFields()
        try PlanPolicy.check(note, Rule.note, limit: PlanPolicy.maxNote, lines: true, empty: true)
        form.item.title = title.clean
        form.item.note = note
        form.item.tags = try selectedTags()
        form.item.planned = planned.map(PlanPolicy.calendar.startOfDay(for:))
        form.item.plannedClock = form.item.planned == nil ? nil : plannedClock
        form.item.estimatedMinutes = estimatedMinutes
        form.item.due = due
        return try form.checked()
    }

    func checkedOmni() throws -> OmniEditDraft {
        guard useOmni, var draft = external, draft.id == nil, draft.values.parentID == parent?.remoteID,
              draft.version == version else { throw PlanPolicy.invalid }
        try validateFields()
        guard note.isEmpty else { throw Rule.localNote }
        _ = try selectedTags()
        draft.values.title = title.clean
        draft.values.estimatedMinutes = estimatedMinutes
        if let day = planned, let clock = plannedClock {
            guard let exact = clock.exactDate(on: day) else { throw PlanPolicy.invalid }
            draft.values.planned = exact
        } else {
            draft.values.planned = planned
        }
        draft.values.due = due
        draft.values.tagIDs = tagIDs
        try draft.values.validate()
        return draft
    }
}

extension InlineTaskDraft {
    static func prepare(_ request: PlanCreationRequest, items: [PlanItem], preferences: PlanPreferences,
                        catalog: OmniCatalog?, enabled: Bool, pending: Bool) throws -> Self {
        guard let insertion = request.insertion else {
            let result = try request.resolve(items: items, preferences: preferences, catalog: catalog,
                                             enabled: enabled, pending: pending)
            return try Self(request: request, resolved: result)
        }
        let anchor = insertion.anchor
        let local: PlanForm?
        let remote: OmniEditDraft?
        if anchor.origin == .omniFocus {
            guard enabled else { throw ExtensionPreferences.unavailable }
            guard !pending else { throw OmniWritePolicy.pending }
            remote = try InlineOmniWrite.prepare(anchor, kind: insertion.kind, items: items, preferences: preferences,
                                                 catalog: catalog, version: request.version)
            local = nil
        } else {
            local = try request.resolve(items: items, preferences: preferences, catalog: catalog,
                                        enabled: enabled, pending: pending).local
            remote = nil
        }
        return try Self(anchor: anchor, kind: insertion.kind, version: request.version, items: items,
                        catalog: catalog, local: local, external: remote)
    }

    /// Compare the typed row, not the copy from which date expressions have
    /// already been removed. A late field edit must survive a rejected write.
    func matchesLocalInput(_ live: Self) -> Bool {
        !useOmni && !live.useOmni && version == live.version && anchor == live.anchor &&
            depth == live.depth && local?.item == live.local?.item &&
            title.utf8.elementsEqual(live.title.utf8) && note.utf8.elementsEqual(live.note.utf8) &&
            planned == live.planned && plannedClock == live.plannedClock && due == live.due &&
            estimatedMinutes == live.estimatedMinutes && tagIDs == live.tagIDs &&
            manualSchedule == live.manualSchedule && manualEstimate == live.manualEstimate &&
            ignoredFragments == live.ignoredFragments
    }

    @MainActor private func validatedLocal(store: PlanStore, enabled: Bool) throws -> PlanItem {
        let checked = try checkedLocal()
        let work = try store.preferences.workScope.resolve(catalog: enabled ? store.catalog : nil)
        guard !work.unavailable, work.includes(checked) else { throw PlanWorkScope.outside }
        try store.preferences.checkEditedTags(checked.tags, replacing: [], catalog: enabled ? store.catalog : nil)
        return checked
    }

    @MainActor func saveLocal(store: PlanStore, enabled: Bool) throws -> PlanItem {
        try store.checkRevision(version)
        let checked = try validatedLocal(store: store, enabled: enabled)
        try store.save(checked, replacing: nil)
        return store.items.first(where: { $0.id == checked.id }) ?? checked
    }

    @MainActor func saveLocalFromUI(store: PlanStore, enabled: Bool,
                                    verifyBeforeCommit: @MainActor () throws -> Void) async throws -> PlanItem {
        guard version == store.generation else { throw PlanArchivePolicy.stale }
        let checked = try validatedLocal(store: store, enabled: enabled)
        try await store.saveFromUI(checked, replacing: nil, version: version, verifyBeforeCommit: verifyBeforeCommit)
        return store.items.first(where: { $0.id == checked.id }) ?? checked
    }
}
