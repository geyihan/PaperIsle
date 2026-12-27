import Foundation
import IsleCore
import OSLog

extension ActionSnapshot {
    func reviewQueue(in allowed: Set<String>? = nil) -> [ProjectActivity] {
        projects.values.filter {
            (allowed?.contains($0.id) ?? true) && ($0.project.status == .active || $0.project.status == .onHold)
        }.sorted {
            let a = $0.project.nextReviewDate ?? .distantFuture
            let b = $1.project.nextReviewDate ?? .distantFuture
            return a == b ? $0.id < $1.id : a < b
        }
    }
}

/// Freeze the exact set of terminal members. A project revision alone need
/// not change when a child is moved or added. Never transmit child titles.
struct ProjectExit: Equatable, Encodable, Sendable {
    private enum CodingKeys: CodingKey { case dropped, revisions }
    static let blocked = Problem("仅支持非重复的活跃项目。请先核对未结、失联、继承完成或重复的任务。")
    let dropped: [String:Bool]
    // Nil preserves the standalone review protocol. An empty dictionary is
    // still a closeout and requires a verified note, even with no remote tasks.
    let revisions: [String:Int64]?
    // Local read-back evidence only. Neither the completion dates nor the
    // occurrence IDs from other projects belong in the automation request.
    private let completedAt: [String: Date]
    private let knownOccurrences: Set<String>

    init(project: OmniCatalog.Project, items: [PlanItem], catalog: OmniCatalog, closeout: Bool = false) throws {
        if closeout {
            guard project.revisionDate != nil, !TaskLinkPolicy.isOccurrenceID(project.id) else { throw Self.blocked }
            try catalog.validate(items: items)
        }
        guard project.status == .active, project.repeating == false,
              catalog.projects.first(where: { $0.id == project.id }) == project else { throw Self.blocked }
        var members = [String:Bool]()
        var frozen = [String:Int64]()
        var dates = [String: Date]()
        for item in items where item.project?.id == project.id {
            if item.origin != .omniFocus && !closeout { continue }
            guard !item.missing, item.status == .done || item.status == .cancelled else { throw Self.blocked }
            // Local and Markdown work can block completion, but neither its
            // identity nor its content belongs in the automation request.
            guard item.origin == .omniFocus else { continue }
            guard let id = item.remoteID, TaskLinkPolicy.validID(id),
                  !TaskLinkPolicy.isOccurrenceID(id), let state = catalog.completionStates?[id],
                  !state.repeating, !state.past, let modified = state.modified,
                  members.updateValue(item.status == .cancelled, forKey: id) == nil else { throw Self.blocked }
            if closeout {
                guard modified > .zero else { throw Self.blocked }
                frozen[id] = modified
                if item.status == .done {
                    guard let date = item.completed, let normalized = try? OmniAutomation.Clock.normalized(date)
                    else { throw Self.blocked }
                    dates[id] = normalized
                }
            }
        }
        dropped = members
        revisions = closeout ? frozen : nil
        completedAt = dates
        knownOccurrences = closeout ? Set(items.lazy.compactMap(\.remoteID).filter(TaskLinkPolicy.isOccurrenceID)) : []
    }

    func verify(_ snapshot: OmniSnapshot, project: String) throws {
        var remaining = dropped
        for item in snapshot.items {
            // PlanStore assigns a fresh review identity when a new historical
            // copy arrives, even if that copy is now outside this project.
            if revisions != nil, let source = TaskLinkPolicy.occurrenceSource(item.id),
               dropped[source] != nil, !knownOccurrences.contains(item.id) { throw OmniSafety.unknown }
            guard item.project?.id == project else { continue }
            guard let wasDropped = remaining.removeValue(forKey: item.id),
                  item.status == (wasDropped ? .dropped : .completed),
                  let state = snapshot.catalog.completionStates?[item.id], !state.repeating, !state.past
            else { throw OmniSafety.unknown }
            if let revisions {
                guard let modified = revisions[item.id], state.modified == modified else { throw OmniSafety.unknown }
                if !wasDropped {
                    guard let date = item.completed, let observed = try? OmniAutomation.Clock.normalized(date),
                          completedAt[item.id] == observed else { throw OmniSafety.unknown }
                }
            }
        }
        guard remaining.isEmpty else { throw OmniSafety.unknown }
    }
}

struct ProjectChange: Encodable, Identifiable, Sendable {
    // Only these exact JSON.stringify replies prove that no change ran.
    // A permission error can also occur after dispatch, so it is uncertain.
    private enum UnsentReply: String {
        case rejected = #"{"rejected":true}"#
        case unavailable = #"{"failure":"unavailable"}"#
    }

    enum Kind: String, Encodable, Sendable { case mark, interval, pause, resume, complete, drop
        var closing: Bool { self == .complete || self == .drop }
    }
    let exit: ProjectExit?
    typealias Period = OmniCatalog.ReviewInterval
    let project: OmniCatalog.Project
    let folders: [String]
    let kind: Kind
    let interval: Period?
    var id: String { project.id }
    var title: String {
        switch kind {
        case .mark: "标记已回顾"
        case .interval: "调整回顾周期"
        case .pause: "暂停项目"
        case .resume: "恢复项目"
        case .complete: "完成项目"
        case .drop: "放弃项目"
        }
    }
    init(_ p: OmniCatalog.Project, kind: Kind, interval: Period? = nil, folders: [String] = [], exit: ProjectExit? = nil) throws {
        guard kind.closing == (exit != nil), exit?.revisions == nil || kind == .complete else { throw ProjectExit.blocked }
        self.exit = exit
        guard p.revisionDate != nil, TaskLinkPolicy.validID(p.id),
              folders.first == p.folderID, folders.count <= PlanPolicy.maxDepth,
              Set(folders).count == folders.count, folders.allSatisfy(TaskLinkPolicy.validID),
              p.status == .active || p.status == .onHold else { throw OmniSafety.stale }
        switch kind {
        case .mark:
            guard p.nativeReview == true, p.reviewInterval != nil, p.nextReviewDate != nil else { throw OmniSafety.stale }
        case .interval:
            guard let interval, Period.range.contains(interval.steps), p.reviewInterval != nil,
                  p.reviewInterval != interval else { throw OmniSafety.stale }
        case .complete, .drop:
            guard p.status == .active, p.repeating == false, interval == nil else { throw ProjectExit.blocked }
        case .pause: guard p.status == .active else { throw OmniSafety.stale }
        case .resume: guard p.status == .onHold else { throw OmniSafety.stale }
        }
        self.project = p
        self.kind = kind
        self.folders = folders
        self.interval = kind == .interval ? interval : nil
    }

    // Re-read the target in the same host call as the mutation. No synthesized
    // next-review date. Only a host with a native operation can mark a review.
    static let expression = #"""
    function change(request) {
        \#(OmniSafety.checkPath)
        const before = request.project
        const ms = value => value == null ? null : value.getTime()
        const key = value => value == null ? null : value.id.primaryKey
        const reject = () => JSON.stringify({rejected:true})
        const p = Project.byIdentifier(before.id)
        if (!p || key(p) !== before.id || p.name.trim() !== before.name ||
            !samePath(p, request.folders) ||
            ms(p.modified ?? (p.task && p.task.modified)) !== before.revisionDate ||
            p.status !== (before.status === 'active' ? Project.Status.Active : Project.Status.OnHold) ||
            ms(p.lastReviewDate) !== (before.lastReviewDate ?? null) ||
            ms(p.nextReviewDate) !== (before.nextReviewDate ?? null)) return reject()
        const cycle = p.reviewInterval
        if ((cycle == null) !== (before.reviewInterval == null) || (cycle &&
            (cycle.unit !== before.reviewInterval.unit || cycle.steps !== before.reviewInterval.steps))) return reject()
        switch (request.kind) {
        case 'mark':
            if (typeof p.markReviewed !== 'function') return reject()
            p.markReviewed()
            break
        case 'interval':
            cycle.steps = request.interval.steps
            cycle.unit = request.interval.unit
            p.reviewInterval = cycle
            break
        case 'complete':
        case 'drop': {
            const closing = request.kind === 'complete' ? Project.Status.Done : Project.Status.Dropped
            if (closing == null || p.status !== Project.Status.Active || before.repeating !== false ||
                p.repetitionRule !== null || !p.task || p.task.repetitionRule !== null ||
                p.task.effectiveDropDate != null || p.task.effectiveCompletionDate != null ||
                !request.exit || !request.exit.dropped) return reject()
            const expected = new Map(Object.entries(request.exit.dropped))
            const frozen = request.exit.revisions
            if (frozen !== undefined && (request.kind !== 'complete' || !frozen ||
                typeof frozen !== 'object' || Array.isArray(frozen))) return reject()
            const revisions = frozen === undefined ? null : new Map(Object.entries(frozen))
            if (revisions && revisions.size !== expected.size) return reject()
            const tasks = flattenedTasks
            if (!Number.isInteger(tasks.length) || tasks.length < 0 ||
                tasks.length > \#(PlanPolicy.maxRemote + OmniCatalog.maxProjects)) return reject()
            for (const task of tasks) {
                if (task.project === undefined) return reject()
                if (task.project !== null) continue
                if (task.containingProject === undefined) return reject()
                if (key(task.containingProject) !== before.id) continue
                const id = key(task)
                if (!expected.has(id) || task.repetitionRule !== null || task.isPastOccurrence === true) return reject()
                const dropped = expected.get(id)
                if (dropped ? task.dropDate == null :
                    (task.completed !== true || task.completionDate == null || task.effectiveDropDate != null)) return reject()
                if (revisions) {
                    const modified = revisions.get(id), observed = task.modified
                    const terminal = dropped ? task.dropDate : task.completionDate
                    if (!Number.isSafeInteger(modified) || modified <= 0 || observed == null ||
                        typeof observed.getTime !== 'function' || ms(observed) !== modified ||
                        (task.isPastOccurrence !== undefined && task.isPastOccurrence !== false) ||
                        typeof dropped !== 'boolean' || typeof terminal.getTime !== 'function' ||
                        !Number.isSafeInteger(ms(terminal)) ||
                        (dropped ? task.completed === true || task.completionDate != null : task.dropDate != null))
                        return reject()
                }
                expected.delete(id)
            }
            if (expected.size !== 0) return reject()
            p.status = closing
            break
        }
        case 'pause': p.status = Project.Status.OnHold; break
        case 'resume': p.status = Project.Status.Active; break
        default: return reject()
        }
        return JSON.stringify({id:key(p)})
    }
    """#

    func verify(_ catalog: OmniCatalog, now: Date, scope: PlanWorkScope = .init()) throws {
        let expected: OmniCatalog.ProjectStatus? = switch kind {
        case .pause: .onHold
        case .resume: .active
        case .complete: .done
        case .drop: .dropped
        default: project.status
        }
        guard try OmniSafety.ancestry(id, in: catalog, scope: scope) == folders,
              let row = catalog.projects.first(where: { $0.id == id }),
              row.folderID == project.folderID, row.name == project.name,
              row.status == expected, !kind.closing || row.repeating == false,
              row.reviewInterval == (kind == .interval ? interval : project.reviewInterval)
        else { throw OmniSafety.unknown }
        if exit?.revisions != nil {
            guard let before = project.revisionDate, let after = row.revisionDate,
                  let original = try? OmniAutomation.Clock.normalized(before),
                  let updated = try? OmniAutomation.Clock.normalized(after), updated >= original
            else { throw OmniSafety.unknown }
        }
        if kind == .mark {
            guard let date = row.lastReviewDate, PlanPolicy.calendar.isDate(date, inSameDayAs: now),
                  let next = row.nextReviewDate, next > date, next != project.nextReviewDate else { throw OmniSafety.unknown }
        } else {
            guard row.lastReviewDate == project.lastReviewDate,
                  kind == .interval || row.nextReviewDate == project.nextReviewDate
            else { throw OmniSafety.unknown }
        }
    }

    @MainActor func run(model: Workspace, version: UUID, permit: OmniAutomation.Permit,
                        closeout: CloseoutCompletionProof? = nil, transport: OmniTaskWriter.Transport? = nil,
                        reader: OmniPlanReader = .init()) async throws {
        let store = model.plans, sync = model.omniRefresh
        let access = model.extensions
        guard (exit?.revisions != nil) == (closeout != nil),
              permit.current, model.companionEnabled, !model.inProgress, let catalog = store.catalog
        else { throw OmniSafety.stale }
        if let closeout {
            guard closeout.project == id, closeout.version == version,
                  permit.identity == sync.permit.identity else { throw OmniSafety.stale }
        }
        try store.checkRevision(version)
        try OmniSafety.check(project, catalog: catalog, scope: store.preferences.workScope)
        let scope = store.preferences.workScope
        guard try OmniSafety.ancestry(id, in: catalog, scope: scope) == folders else { throw OmniSafety.stale }
        try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
        if let exit {
            guard try ProjectExit(project: project, items: store.items, catalog: catalog, closeout: closeout != nil) == exit
            else { throw OmniSafety.stale }
        }
        let input = try OmniAutomation.Clock.encode(self, limitError: ProjectExit.blocked)
        try closeout?.check(model)
        let verifyFiles: (@Sendable () throws -> Void)?
        if let closeout { verifyFiles = { try closeout.verifyFiles() } }
        else { verifyFiles = nil }
        try sync.beginWrite(.editor, operation: .project, store: store)
        defer { sync.endWrite() }
        // Only the first dispatch can prove the mutation never ran. A
        // withdrawn read-back must retain the durable verification marker.
        var awaitingVerification = false
        do {
            try await OmniAutomation.checkingBeforeDispatch({ try closeout?.checkBeforeDispatch(in: model) }) {
                let response = try await permit.scoped {
                    try await OmniAutomation.perform(closeout == nil ? .standard : .taskWrite) {
                        if let transport { return try transport(input) }
                        return try OmniFocusScript.run(input, source: OmniTaskWriteScript.program(Self.expression))
                    }
                }
                guard !response.isEmpty, response.count <= OmniFocusScript.outputLimit else { throw OmniSafety.unknown }
                if let reply = String(data: response, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   UnsentReply(rawValue: reply) != nil {
                    throw TaskNotCreated(OmniSafety.stale.message)
                }
                awaitingVerification = true
                guard permit.current, access.sameOmniSettings(as: model.extensions),
                      OmniReceiptEnvelope.matches(response, fields: OmniWritePolicy.one),
                      (try JSONSerialization.jsonObject(with: response) as? [String:String]) == ["id": id]
                else { throw OmniSafety.unknown }
                try store.checkRevision(version)
                _ = try await OmniPlanSync.run(.manual, store: store, preferences: { model.extensions },
                    reader: reader, verifyingWrite: true, permit: permit, verifyReadbackFiles: verifyFiles,
                    validateReadback: {
                        try verify($0.catalog, now: Date(), scope: scope)
                        try exit?.verify($0, project: id)
                        try closeout?.check(model)
                    }, links: model.verifiedOmniLinks)
            }
            sync.wroteVerified()
            OmniWritePolicy.log.info("Project update verified")
        } catch is TaskNotCreated where !awaitingVerification {
            OmniWritePolicy.log.info("Project change rejected before mutation")
            throw OmniSafety.stale
        } catch {
            OmniWritePolicy.log.warning("Project update could not be verified")
            sync.wroteTask(.needsRefresh(OmniSafety.unknown.message))
            throw OmniSafety.unknown
        }
    }
}
