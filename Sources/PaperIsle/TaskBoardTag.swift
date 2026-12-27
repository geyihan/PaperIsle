import Foundation
import IsleCore
import OSLog

/// A missing capability is not permission to adjust a potentially exclusive group.
struct TaskBoardTags: Sendable {
    struct Choice: Encodable, Equatable, Sendable, Identifiable {
        let tag: PlanFacet
        let ancestors: [String]
        var id: String { tag.id }
    }

    static let invalid = Problem("看板标签已失效或与其他功能冲突。请同步后重新绑定活动的非互斥末级标签。")
    let available: [String:Choice]
    let ordered: [Choice]

    init(catalog: OmniCatalog? = nil, preferences: PlanPreferences = .init(), rules: ActionRules = .init()) {
        guard let catalog, let tags = catalog.tags, tags.count <= OmniCatalog.maxTags,
              catalog.capabilities?.exclusive == true, let exclusive = catalog.mutuallyExclusiveTagIDs,
              let dropped = catalog.droppedTagIDs, let metadata = catalog.tagMeta else {
            available = [:]
            ordered = []
            return
        }
        var reserved = preferences.quadrantConfig?.managed ?? []
        if let id = preferences.effectiveCapacity.milestoneTagID { reserved.insert(id) }
        if let id = rules.waitingTag { reserved.insert(id) }
        let groups = Set(tags.map { Array($0.path.dropLast()) })
        let paths = Dictionary(grouping: tags, by: \.path)
        var result = [String:Choice]()
        for tag in tags where !groups.contains(tag.path) && !tag.path.isEmpty && tag.path.count <= PlanPolicy.maxDepth {
            var chain = [String]()
            for index in tag.path.indices {
                guard let level = paths[Array(tag.path[...index])], level.count == OmniWritePolicy.one,
                      let id = level.first?.id, TaskLinkPolicy.validID(id), !TaskLinkPolicy.isOccurrenceID(id),
                      !reserved.contains(id), !exclusive.contains(id), !dropped.contains(id),
                      metadata[id]?.status == .active else { break }
                chain.append(id)
            }
            guard chain.count == tag.path.count, chain.last == tag.id else { continue }
            result[tag.id] = Choice(tag: tag, ancestors: Array(chain.dropLast()))
        }
        available = result
        ordered = tags.compactMap { result[$0.id] }
    }

    func check(_ state: TaskBoardState) throws {
        try state.validate()
        for id in state.columns.compactMap(\.tag) where available[id] == nil { throw Self.invalid }
    }
}

/// Only the chosen tag, mapped removals and existing ID set cross the bridge.
/// Neither a card drag nor saving a binding ever submits this command.
struct TaskBoardTagCommand: Encodable, Equatable, Sendable {
    let target: OmniTarget
    let folders: [String]
    let before: [String]
    let chosen: TaskBoardTags.Choice
    let removed: [TaskBoardTags.Choice]
    var after: Set<String> { Set(before).subtracting(removed.map(\.id)).union([chosen.id]) }

    func validate() throws {
        let removals = Set(removed.map(\.id))
        guard !target.group, target.project != nil, target.id != target.parent,
              folders.count <= PlanPolicy.maxDepth, Set(folders).count == folders.count,
              before.count <= PlanPolicy.maxTags, Set(before).count == before.count,
              removals.count == removed.count, removed.count < TaskBoardLane.allCases.count,
              !removals.contains(chosen.id), removals.isSubset(of: Set(before)),
              after.count <= PlanPolicy.maxTags, after != Set(before) else { throw PlanPolicy.invalid }
        try OmniCatalog.CompletionState.validateRevision(target.modified)
        var ids = before + folders + [target.id] + [target.project, target.parent].compactMap { $0 }
        for choice in [chosen] + removed {
            try choice.tag.validate()
            let path = choice.ancestors + [choice.id]
            guard path.count == choice.tag.path.count, path.count <= PlanPolicy.maxDepth,
                  Set(path).count == path.count else { throw PlanPolicy.invalid }
            ids.append(contentsOf: path)
        }
        guard ids.allSatisfy({ TaskLinkPolicy.validID($0) && !TaskLinkPolicy.isOccurrenceID($0) })
        else { throw PlanPolicy.invalid }
    }

    static let expression = #"""
    function changeBoardTags(request) {
        \#(OmniTarget.checks)
        \#(OmniSafety.checkPath)
        const reject = () => JSON.stringify({rejected:true})
        const r = request.target, item = lookup(r.id)
        if (!r.project || r.group || !resolve(item,r,true) ||
            !samePath(item.containingProject,request.folders) ||
            item.containingProject.repetitionRule !== null ||
            item.containingProject.status !== Project.Status.Active) return reject()
        const sameTags = ids => {
            const live = item.tags.map(key), unique = new Set(live)
            return live.length === ids.size && unique.size === ids.size && live.every(id => ids.has(id))
        }
        const before = new Set(request.before)
        if (!sameTags(before)) return reject()
        const list = flattenedTags
        if (!list || list.length > \#(OmniCatalog.maxTags)) return reject()
        const byID = new Map(), parents = new Set()
        for (const tag of list) {
            const id = key(tag)
            if (!id || byID.has(id)) return reject()
            byID.set(id,tag)
            if (tag.parent) parents.add(key(tag.parent))
        }
        function checked(choice) {
            const ids = choice.ancestors.concat([choice.tag.id])
            const tag = byID.get(choice.tag.id)
            if (!tag || parents.has(key(tag))) return null
            let current = tag
            for (let i = ids.length - 1; i >= 0; i--) {
                if (!current || key(current) !== ids[i] || current.name !== choice.tag.path[i] ||
                    current.status !== Tag.Status.Active || current.childrenAreMutuallyExclusive !== false) return null
                current = current.parent
            }
            return current === null ? tag : null
        }
        const chosen = checked(request.chosen), removed = request.removed.map(checked)
        if (!chosen || removed.some(t => !t || !before.has(key(t)))) return reject()
        // Never remove a tag if the addition itself failed or changed unrelated tags.
        const next = new Set(before)
        if (!before.has(key(chosen))) {
            item.addTags([chosen])
            next.add(key(chosen))
            if (!sameTags(next)) throw Error()
        }
        if (removed.length) item.removeTags(removed)
        for (const tag of removed) next.delete(key(tag))
        if (!sameTags(next)) throw Error()
        return JSON.stringify({id:r.id})
    }
    """#

    static let transport: OmniTaskWriter.Transport = {
        try OmniFocusScript.run($0, source: OmniTaskWriteScript.program(expression))
    }

    func send(_ transport: @escaping OmniTaskWriter.Transport) async throws -> Bool {
        try validate()
        let input = try OmniAutomation.Clock.encode(self)
        let response = try await OmniAutomation.perform { try transport(input) }
        guard response.count <= OmniFocusScript.outputLimit,
              OmniReceiptEnvelope.matches(response, fields: OmniWritePolicy.one) else { throw OmniSafety.unknown }
        if (try? JSONDecoder().decode([String:Bool].self, from: response)) == ["rejected":true] { return false }
        guard (try? JSONDecoder().decode([String:String].self, from: response)) == ["id":target.id]
        else { throw OmniSafety.unknown }
        return true
    }
}

@MainActor struct TaskBoardTagPlan: Identifiable {
    let id = UUID()
    let item: PlanItem
    let command: TaskBoardTagCommand
    let version: UUID
    let snapshot: TaskBoardArchive.Snapshot
    let rules: ActionRules
    let permit: OmniAutomation.Permit

    init(item: PlanItem, lane: TaskBoardLane, projection: TaskBoardProjection,
         snapshot: TaskBoardArchive.Snapshot, version: UUID, store: PlanStore,
         settings: ActionPreferences, permit: OmniAutomation.Permit) throws {
        try settings.checkRevision()
        try store.checkRevision(version)
        try TaskBoardArchive(home: store.reportHome).check(snapshot)
        try projection.checkBinding(item.reviewIdentity, lane: lane, snapshot: snapshot, version: version)
        guard permit.current, item.origin == .omniFocus, let catalog = store.catalog,
              let binding = snapshot.state.columns.first(where: { $0.id == lane })?.tag
        else { throw TaskBoardPolicy.stale }
        let target = try OmniTarget.Index(store).target(item)
        guard !target.group, let project = target.project,
              catalog.projects.contains(where: { $0.id == project && $0.status == .active && $0.repeating == false }),
              catalog.displayOnly?.contains(target.id) == false else { throw OmniAction.restricted }
        let rules = settings.values.rules
        let directory = TaskBoardTags(catalog: catalog, preferences: store.preferences, rules: rules)
        try directory.check(snapshot.state)
        guard let chosen = directory.available[binding] else { throw TaskBoardTags.invalid }
        let managed = Set(snapshot.state.columns.compactMap(\.tag))
        let removed = try item.tags.filter { managed.contains($0.id) && $0.id != binding }.map { tag in
            guard let choice = directory.available[tag.id], choice.tag == tag else { throw TaskBoardTags.invalid }
            return choice
        }
        let command = TaskBoardTagCommand(target: target,
            folders: try OmniSafety.ancestry(project, in: catalog, scope: store.preferences.workScope),
            before: item.tags.map(\.id), chosen: chosen, removed: removed)
        guard command.after != Set(command.before) else { throw OmniWritePolicy.noChange }
        try command.validate()
        self.item = item
        self.snapshot = snapshot
        self.command = command
        self.version = version
        self.rules = rules
        self.permit = permit
    }

    func verify(_ snapshot: OmniSnapshot, previous: OmniCatalog?, preferences: PlanPreferences) throws {
        let target = command.target, catalog = snapshot.catalog
        let directory = TaskBoardTags(catalog: catalog, preferences: preferences, rules: rules)
        let original = previous?.taskMeta?[target.id], current = catalog.taskMeta?[target.id]
        // Use the remote instant, not the local calendar override. Availability
        // itself can change when a tag is added or removed.
        guard let previous, let row = snapshot.items.first(where: { $0.id == target.id }), row.status == .open,
              let project = target.project, row.project?.id == project, row.project == item.project,
              row.title == item.title, row.due == item.due, row.planned == previous.plannedDates?[target.id],
              original?.estimatedMinutes == current?.estimatedMinutes, original?.flagged == current?.flagged,
              original?.deferDate == current?.deferDate, original?.sequential == current?.sequential,
              catalog.parents[target.id] == target.parent, !catalog.parents.values.contains(target.id),
              catalog.displayOnly?.contains(target.id) == false,
              catalog.projects.contains(where: { $0.id == project && $0.status == .active && $0.repeating == false }),
              try OmniSafety.ancestry(project, in: catalog, scope: preferences.workScope) == command.folders,
              let revision = catalog.completionStates?[target.id], !revision.past, !revision.repeating,
              let modified = revision.modified, modified >= target.modified,
              !OmniCompletionAccess(enabled: true, catalog: catalog).belongsToSeries(target.id),
              ExistingTaskLink.isCurrent(target.id, catalog: catalog), Set(row.tags.map(\.id)) == command.after,
              Set(row.tags) == Set(item.tags.filter { command.after.contains($0.id) }).union([command.chosen.tag]),
              ([command.chosen] + command.removed).allSatisfy({ directory.available[$0.id] == $0 })
        else { throw OmniSafety.unknown }
    }

    func submit(store: PlanStore, settings: ActionPreferences, sync: OmniRefreshController,
                preferences: () -> ExtensionPreferences, reader: OmniPlanReader,
                checkAccess: () throws -> Void = {},
                transport: @escaping OmniTaskWriter.Transport = TaskBoardTagCommand.transport,
                links: () throws -> [TaskLink]) async throws {
        let initial = preferences()
        let archive = TaskBoardArchive(home: store.reportHome)
        func check() throws {
            try Task.checkCancellation()
            guard permit.current, OmniPlanSync.Trigger.manual.permitted(initial),
                  initial.sameOmniSettings(as: preferences()), settings.values.rules == rules else { throw OmniSafety.stale }
            try checkAccess()
            try settings.checkRevision()
            try store.checkRevision(version)
            try archive.check(snapshot)
        }
        try check()
        try sync.beginWrite(.editor, operation: .board, items: [item], store: store)
        defer { sync.endWrite() }
        try check()
        try store.taskLinks.checkRevision()
        try command.validate()
        let checkLinks = store.taskLinks.reviewRevisionCheck()
        let accepted: Bool
        do {
            // A column can be rebound without advancing the plan revision.
            // Recheck the same preview just before sending the mutation.
            accepted = try await OmniAutomation.checkingBeforeDispatch({ [snapshot] in
                try checkLinks()
                try archive.check(snapshot)
            }) {
                try await permit.scoped { try await command.send(transport) }
            }
        }
        catch let rejected as TaskNotCreated { throw rejected }
        catch {
            sync.wroteTask(.needsRefresh(OmniSafety.unknown.message))
            throw OmniSafety.unknown
        }
        guard accepted else { throw OmniSafety.stale }
        do {
            try check()
            _ = try await OmniPlanSync.run(.manual, store: store, preferences: preferences, reader: reader,
                verifyingWrite: true, permit: permit, validateReadback: {
                    try check()
                    try verify($0, previous: store.catalog, preferences: store.preferences)
                }, links: links)
            sync.wroteVerified()
            OmniWritePolicy.log.info("Board tag change verified")
        } catch {
            sync.wroteTask(.needsRefresh(OmniSafety.unknown.message))
            throw OmniSafety.unknown
        }
    }
}
