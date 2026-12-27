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
    static let blocked = Problem("仅支持非重复的活跃项目。请先核对未结、失联、继承完成或重复的任务。")
    let dropped: [String:Bool]

    init(project: OmniCatalog.Project, items: [PlanItem], catalog: OmniCatalog) throws {
        guard project.status == .active, project.repeating == false,
              catalog.projects.first(where: { $0.id == project.id }) == project else { throw Self.blocked }
        var members = [String:Bool]()
        for item in items where item.origin == .omniFocus && item.project?.id == project.id {
            guard !item.missing, let id = item.remoteID, TaskLinkPolicy.validID(id),
                  !TaskLinkPolicy.isOccurrenceID(id), let state = catalog.completionStates?[id],
                  !state.repeating, !state.past, state.modified != nil,
                  item.status == .done || item.status == .cancelled,
                  members.updateValue(item.status == .cancelled, forKey: id) == nil else { throw Self.blocked }
        }
        dropped = members
    }

    func verify(_ snapshot: OmniSnapshot, project: String) throws {
        var remaining = dropped
        for item in snapshot.items where item.project?.id == project {
            guard let wasDropped = remaining.removeValue(forKey: item.id),
                  item.status == (wasDropped ? .dropped : .completed),
                  let state = snapshot.catalog.completionStates?[item.id], !state.repeating, !state.past
            else { throw OmniSafety.unknown }
        }
        guard remaining.isEmpty else { throw OmniSafety.unknown }
    }
}

struct ProjectChange: Encodable, Identifiable, Sendable {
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
        guard kind.closing == (exit != nil) else { throw ProjectExit.blocked }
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
                if (expected.get(id) ? task.dropDate == null :
                    (task.completed !== true || task.completionDate == null || task.effectiveDropDate != null)) return reject()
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
        if kind == .mark {
            guard let date = row.lastReviewDate, PlanPolicy.calendar.isDate(date, inSameDayAs: now),
                  let next = row.nextReviewDate, next > date, next != project.nextReviewDate else { throw OmniSafety.unknown }
        } else {
            guard row.lastReviewDate == project.lastReviewDate,
                  kind == .interval || row.nextReviewDate == project.nextReviewDate
            else { throw OmniSafety.unknown }
        }
    }

    @MainActor func run(model: Workspace, version: UUID, permit: OmniAutomation.Permit) async throws {
        let store = model.plans, sync = model.omniRefresh
        let access = model.extensions
        guard permit.current, model.companionEnabled, !model.inProgress, let catalog = store.catalog else { throw OmniSafety.stale }
        try store.checkRevision(version)
        try OmniSafety.check(project, catalog: catalog, scope: store.preferences.workScope)
        let scope = store.preferences.workScope
        guard try OmniSafety.ancestry(id, in: catalog, scope: scope) == folders else { throw OmniSafety.stale }
        try MaterialReviewStamp(model, customer: nil).checkAccess(model.files)
        if let exit {
            guard try ProjectExit(project: project, items: store.items, catalog: catalog) == exit else { throw OmniSafety.stale }
        }
        let input = try OmniAutomation.Clock.encode(self, limitError: ProjectExit.blocked)
        try sync.beginWrite(.editor)
        defer { sync.endWrite() }
        do {
            let response = try await permit.scoped {
                try await OmniAutomation.perform {
                    try OmniFocusScript.run(input, source: OmniTaskWriteScript.program(Self.expression))
                }
            }
            if (try? JSONDecoder().decode([String:Bool].self, from: response)) == ["rejected": true] {
                throw TaskNotCreated(OmniSafety.stale.message)
            }
            guard permit.current, access.sameOmniSettings(as: model.extensions),
                  (try JSONSerialization.jsonObject(with: response) as? [String:String]) == ["id": id]
            else { throw OmniSafety.unknown }
            try store.checkRevision(version)
            _ = try await OmniPlanSync.run(.manual, store: store, preferences: { model.extensions },
                reader: .init(), verifyingWrite: true, permit: permit,
                validateReadback: {
                    try verify($0.catalog, now: Date(), scope: scope)
                    try exit?.verify($0, project: id)
                }, links: model.verifiedOmniLinks)
            sync.wroteVerified()
            OmniWritePolicy.log.info("Project update verified")
        } catch is TaskNotCreated {
            OmniWritePolicy.log.info("Project change rejected before mutation")
            throw OmniSafety.stale
        } catch {
            sync.wroteTask(.needsRefresh(OmniSafety.unknown.message))
            throw OmniSafety.unknown
        }
    }
}
