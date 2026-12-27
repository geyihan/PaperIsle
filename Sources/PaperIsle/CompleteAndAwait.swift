import Foundation
import IsleCore
import OSLog

struct AwaitCommand: Encodable, Sendable {
    let target: OmniTarget
    let tag: String
    let follow: Date
    let title: String?
    let waiting: String?
    let revision: Int64?
    var folders = [String]()
    static let deadline = Problem("跟进时间不能晚于项目或上级任务的截止时间。")
    static let blocked = Problem("仅支持活动项目的普通末级任务。请核对等待标签、重复规则、自动完成及任务状态。")
    static let expression = #"""
    function runAwait(request) {
        \#(OmniTarget.checks)
        \#(OmniSafety.checkPath)
        const reject = () => JSON.stringify({rejected:true})
        const r = request.target, item = lookup(r.id)
        if (!r.project || r.group || !resolve(item,r,true)) return reject()
        const project = item.containingProject
        if (!samePath(project, request.folders) || !withinDeadline(project, request.follow) ||
            project.status !== Project.Status.Active || project.completedByChildren !== false ||
            project.repetitionRule != null) return reject()
        for (let node = item.parent; node && node.project == null; node = node.parent) {
            if (node.completedByChildren !== false || node.repetitionRule != null ||
                !withinDeadline(node, request.follow)) return reject()
        }
        let tag
        if (typeof Tag.byIdentifier === 'function') tag = Tag.byIdentifier(request.tag)
        else {
            const directory = flattenedTags
            if (!directory || directory.length > \#(OmniCatalog.maxTags)) return reject()
            for (const candidate of directory) if (key(candidate) === request.tag) {
                if (tag) return reject()
                tag = candidate
            }
        }
        if (!tag || key(tag) !== request.tag || tag.status !== Tag.Status.OnHold ||
            item.tags.some(t => key(t) === request.tag)) return reject()
        if (!request.waiting) {
            if (!request.title || !Number.isSafeInteger(request.follow) ||
                request.follow <= Date.now()) return reject()
            const parent = r.parent ? item.parent : project
            const created = new Task(request.title, parent)
            created.addTags([tag])
            created.deferDate = new Date(request.follow)
            return JSON.stringify({id:key(created)})
        }
        const pending = lookup(request.waiting)
        if (!pending || pending === item || !resolve(pending, {
            id:request.waiting, project:r.project, parent:r.parent, modified:request.revision, group:false
        },true) || pending.tags.length !== 1 || key(pending.tags[0]) !== request.tag ||
            millis(pending.deferDate) !== request.follow) return reject()
        item.markComplete()
        return JSON.stringify({id:key(item)})
    }
    """#

    static let transport: OmniTaskWriter.Transport = {
        try OmniFocusScript.run($0, source: OmniTaskWriteScript.program(expression))
    }
    func send(_ transport: @escaping OmniTaskWriter.Transport) async throws -> String {
        let ids = [tag, target.id] + [target.project, target.parent, waiting].compactMap { $0 }
        guard !target.group, target.project != nil, target.id != target.parent,
              ids.allSatisfy({ TaskLinkPolicy.validID($0) && !TaskLinkPolicy.isOccurrenceID($0) }),
              waiting != target.id, waiting == nil || waiting != target.parent,
              folders.count <= PlanPolicy.maxDepth, folders.allSatisfy(TaskLinkPolicy.validID),
              Set(folders).count == folders.count,
              (title == nil) == (waiting != nil), (revision == nil) == (waiting == nil) else { throw Self.blocked }
        try OmniCatalog.CompletionState.validateRevision(target.modified)
        try OmniCatalog.CompletionState.validateRevision(revision)
        if let title { try PlanPolicy.check(title, "等待任务名称", limit: PlanPolicy.maxTitle) }
        let input = try OmniAutomation.Clock.encode(self)
        let response = try await OmniAutomation.perform(.taskWrite) { try transport(input) }
        // The dictionary decoder coalesces duplicate keys. Neither a refusal
        // nor a new identifier is authoritative unless it is the only field.
        guard response.count <= OmniFocusScript.outputLimit,
              OmniReceiptEnvelope.matches(response, fields: OmniWritePolicy.one) else { throw OmniSafety.unknown }
        if (try? JSONDecoder().decode([String:Bool].self, from: response)) == ["rejected":true] {
            throw TaskNotCreated(Self.blocked.message)
        }
        let fields = try JSONDecoder().decode([String:String].self, from: response)
        guard fields.count == OmniWritePolicy.one, let id = fields["id"], TaskLinkPolicy.validID(id),
              !TaskLinkPolicy.isOccurrenceID(id), (waiting == nil ? id != target.id : id == target.id)
        else { throw OmniSafety.unknown }
        return id
    }
}

@MainActor
struct AwaitOperation {
    let store: PlanStore
    let sync: OmniRefreshController
    let journal: AwaitJournal
    let settings: ActionPreferences
    let reader: OmniPlanReader
    let transport: OmniTaskWriter.Transport
    let preferences: () -> ExtensionPreferences
    let links: () throws -> [TaskLink]
    let available: (EntryKey) -> Bool

    func preflight(_ item: PlanItem, tag: String, follow: Date? = nil) throws -> OmniTarget {
        guard let catalog = store.catalog, settings.problem == nil, settings.values.rules.waitingTag == tag,
              catalog.tagMeta?[tag]?.status == .onHold, catalog.droppedTagIDs?.contains(tag) != true,
              !item.tags.contains(where: { $0.id == tag }),
              let project = catalog.projects.first(where: { $0.id == item.project?.id }),
              project.status == .active, project.completedByChildren == false, project.repeating == false,
              catalog.capabilities?.deferred == true
        else { throw AwaitCommand.blocked }
        let target = try OmniTarget.Index(store).target(item)
        guard !target.group, catalog.displayOnly?.contains(target.id) == false else { throw AwaitCommand.blocked }
        func checkDeadline(_ due: Date?) throws {
            if let due, let follow, follow > due { throw AwaitCommand.deadline }
        }
        try checkDeadline(project.dueDate)
        var parent = target.parent
        var seen = Set<String>()
        while let id = parent {
            guard seen.count < PlanPolicy.maxDepth, seen.insert(id).inserted,
                  let meta = catalog.taskMeta?[id], meta.completedByChildren == false,
                  let row = store.items.first(where: { $0.remoteID == id && !$0.missing })
            else { throw AwaitCommand.blocked }
            try checkDeadline(meta.effectiveDueDate)
            try checkDeadline(row.due)
            parent = catalog.parents[id]
        }
        return target
    }

    /// A read between creation and completion advances the local revision.
    /// Capture the current stage separately for each outbound mutation.
    private func dispatch(_ command: AwaitCommand, at stage: AwaitRecord,
                          permit: OmniAutomation.Permit) async throws -> String {
        let checkPlan = store.reviewRevisionCheck(), checkLinks = store.taskLinks.reviewRevisionCheck()
        return try await OmniAutomation.checkingBeforeDispatch({ [journal] in
            try checkPlan()
            try checkLinks()
            guard try journal.read().pending == stage else { throw AwaitJournal.Policy.stale }
        }) {
            try await permit.scoped { try await command.send(transport) }
        }
    }

    func start(item: PlanItem, title: String, tag: String, follow: Date, attach: Bool, version: UUID,
               permit: OmniAutomation.Permit) async throws {
        try store.checkRevision(version)
        try Task.checkCancellation()
        let access = preferences()
        guard OmniPlanSync.Trigger.manual.permitted(access), permit.current,
              let catalog = store.catalog, catalog.taskIDs.count < PlanPolicy.maxRemote,
              store.items.count < PlanPolicy.maxItems else { throw AwaitCommand.blocked }
        let date = try OmniAutomation.Clock.normalized(follow)
        let target = try preflight(item, tag: tag, follow: date)
        guard let project = target.project, date > Date() else { throw PlanPolicy.invalid }
        try PlanPolicy.checkInput(title, "等待任务名称", limit: PlanPolicy.maxTitle)
        let name = title.clean
        try PlanPolicy.check(name, "等待任务名称", limit: PlanPolicy.maxTitle)
        let documents = attach ? item.documentKeys : []
        guard documents.count <= MaterialPolicy.perTask, documents.allSatisfy(available) else { throw Problem(MaterialPolicy.pending) }
        let record = AwaitRecord(token: UUID(), source: target.id, instance: item.reviewIdentity,
                                 modified: target.modified, project: project, parent: target.parent, tag: tag,
                                 follow: date, titleDigest: AwaitRecord.digest(name),
                                 documents: documents, started: Date(),
                                 folders: try OmniSafety.ancestry(project, in: catalog, scope: store.preferences.workScope))
        try sync.beginWrite(.editor, operation: .waiting)
        defer { sync.endWrite() }
        // Recheck local approvals and reference identities under the shared write lease.
        try settings.checkRevision()
        try store.checkRevision(version)
        try store.taskLinks.checkRevision()
        try journal.change(nil, to: record)
        let created: String
        do {
            let command = AwaitCommand(target: target, tag: tag, follow: record.follow, title: name,
                                       waiting: nil, revision: nil, folders: record.folders)
            created = try await dispatch(command, at: record, permit: permit)
        } catch let refusal as TaskNotCreated {
            try journal.change(record, to: nil)
            throw refusal
        } catch { throw pending() }
        do {
            guard !store.items.contains(where: { $0.remoteID == created }) else { throw OmniSafety.unknown }
            var identified = record
            identified.phase = .identified
            identified.waiting = created
            try journal.change(record, to: identified)
            try store.checkRevision(version)
            try await finish(identified, access: access, permit: permit)
        } catch { throw pending() }
    }

    /// Explicit recovery can recheck a known receipt or finish local linking.
    /// An uncertain completion is never sent a second time.
    func recover(_ record: AwaitRecord, permit: OmniAutomation.Permit) async throws {
        guard permit.current else { throw OmniSafety.stale }
        try sync.beginWrite(.editor, operation: .waiting)
        defer { sync.endWrite() }
        guard record.waiting != nil, try journal.read().pending == record else { throw AwaitJournal.Policy.stale }
        do { try await finish(record, access: preferences(), permit: permit) }
        catch { throw pending() }
    }

    private func pending() -> Problem {
        sync.wroteTask(.needsRefresh(OmniSafety.unknown.message))
        return OmniSafety.unknown
    }

    private func finish(_ record: AwaitRecord, access: ExtensionPreferences, permit: OmniAutomation.Permit) async throws {
        guard let waiting = record.waiting else { throw OmniSafety.unknown }
        var progress = record
        func checked() throws {
            try Task.checkCancellation()
            guard permit.current, OmniPlanSync.Trigger.manual.permitted(access),
                  preferences().sameOmniSettings(as: access), try journal.read().pending == progress,
                  let catalog = store.catalog,
                  try OmniSafety.ancestry(record.project, in: catalog, scope: store.preferences.workScope) == record.folders
            else { throw OmniSafety.stale }
        }
        func read(finished: Bool) async throws {
            try checked()
            _ = try await OmniPlanSync.run(.manual, store: store, preferences: preferences, reader: reader,
                verifyingWrite: true, permit: permit, recheck: checked, validateReadback: {
                    try checked()
                    try record.checkPair($0, finished: finished, scope: store.preferences.workScope)
                }, links: links)
            try checked()
        }
        func advance(_ phase: AwaitPhase) throws {
            var next = progress
            next.phase = phase
            try journal.change(progress, to: next)
            progress = next
        }
        if progress.phase == .identified || progress.phase == .created {
            try await read(finished: false)
            if progress.phase == .identified { try advance(.created) }
            guard let source = store.items.first(where: { $0.remoteID == record.source && !$0.missing }),
                  source.reviewIdentity == record.instance,
                  let revision = store.catalog?.completionStates?[waiting]?.modified else { throw OmniSafety.stale }
            try settings.checkRevision()
            let target = try preflight(source, tag: record.tag, follow: record.follow)
            guard target.modified == record.modified, target.project == record.project,
                  target.parent == record.parent else { throw OmniSafety.stale }
            try checked()
            try store.checkRevision(store.generation)
            try advance(.completing)
            let command = AwaitCommand(target: target, tag: record.tag, follow: record.follow, title: nil,
                                       waiting: waiting, revision: revision, folders: record.folders)
            _ = try await dispatch(command, at: progress, permit: permit)
        }
        try await read(finished: true)
        if progress.phase == .completing { try advance(.linking) }
        guard progress.phase == .linking, let catalog = store.catalog,
              let source = store.items.first(where: { $0.remoteID == record.source && !$0.missing }),
              source.reviewIdentity == record.instance,
              let item = store.items.first(where: { $0.remoteID == waiting && !$0.missing }) else { throw OmniSafety.stale }
        let missing = record.documents.filter { !item.documentKeys.contains($0) }
        if !missing.isEmpty {
            guard missing.allSatisfy({ source.documentKeys.contains($0) && available($0) })
            else { throw Problem(MaterialPolicy.pending) }
            var after = item
            try after.appendMaterials(missing.map { TaskMaterial(key: $0, anchor: nil) })
            try store.save(after, replacing: item)
        }
        try journal.change(progress, to: nil, live: Set(catalog.taskIDs))
        sync.wroteVerified()
    }
}
