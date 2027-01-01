import Foundation
import IsleCore
import OSLog

/// The external snapshot, never the user's local day, note or work log.
struct OmniTarget: Codable, Equatable, Sendable {
    let id: String
    let modified: Int64
    let project, parent: String?
    let group: Bool

    struct Index {
        let catalog: OmniCatalog
        let work: PlanWorkScope.Resolution
        let groups: Set<String>
        let closedProjects: Set<String>
        let access: OmniCompletionAccess
        let current: [UUID: PlanItem]

        @MainActor init(_ store: PlanStore) throws {
            guard let catalog = store.catalog, catalog.supportsWriting else { throw OmniWritePolicy.refresh }
            self.catalog = catalog
            work = try store.preferences.workScope.resolve(catalog: catalog)
            groups = Set(catalog.parents.values)
            closedProjects = Set(catalog.projects.compactMap {
                $0.status == .done || $0.status == .dropped ? $0.id : nil
            })
            access = OmniCompletionAccess(enabled: true, catalog: catalog, items: store.items)
            var rows = [UUID: PlanItem]()
            for item in store.items where item.origin == .omniFocus && !item.missing {
                guard rows.updateValue(item, forKey: item.id) == nil else { throw PlanArchivePolicy.invalidSync }
            }
            current = rows
        }

        func target(_ item: PlanItem, writing: Bool = true) throws -> OmniTarget {
            guard current[item.id] == item, work.includes(item), let id = item.remoteID,
                  TaskLinkPolicy.validID(id), !TaskLinkPolicy.isOccurrenceID(id),
                  item.status != .cancelled, !access.isHistorical(id),
                  let state = catalog.completionStates?[id], !state.past,
                  let modified = state.modified else { throw OmniWritePolicy.refresh }
            if writing {
                guard !access.belongsToSeries(id), !state.repeating, item.status != .done,
                      item.project.map({ !closedProjects.contains($0.id) }) ?? true,
                      access.allows(item) else { throw OmniAction.restricted }
            }
            return OmniTarget(id: id, modified: modified, project: item.project?.id,
                              parent: catalog.parents[id], group: groups.contains(id))
        }
    }

    /// Shared by single actions and batch preflight. A reference may have
    /// moved to another project or inherited a repeat since preview.
    static let checks = #"""
    const key = object => object == null ? null : object.id.primaryKey
    const millis = date => date == null ? null : date.getTime()
    const present = value => value == null ? null : value
    const isPast = task => task.isPastOccurrence === true || /[.][0-9]+$/.test(key(task))
    let directory
    function lookup(id) {
        if (typeof Task !== 'undefined' && typeof Task.byIdentifier === 'function') return Task.byIdentifier(id)
        if (!directory) {
            const list = flattenedTasks
            if (list.length > \#(PlanPolicy.maxRemote + OmniCatalog.maxProjects)) throw Error()
            directory = new Map()
            for (const node of list) {
                if (node.project !== null) continue
                const identifier = key(node)
                if (!identifier || directory.has(identifier)) throw Error()
                directory.set(identifier, node)
            }
        }
        return directory.get(id)
    }
    function withinDeadline(t, after) {
        if (!Number.isSafeInteger(after)) return false
        return [t.dueDate, t.effectiveDueDate].every(d => d == null || after <= millis(d))
    }
    function resolve(t, row, writing) {
        if (!t || key(t) !== row.id || t.project !== null || isPast(t) ||
            millis(t.modified) !== row.modified || key(t.containingProject) !== present(row.project) ||
            t.dropDate != null || t.effectiveDropDate != null || t.hasChildren !== row.group) return false
        const project = t.containingProject
        if (writing && t.effectiveCompletionDate != null) return false
        if (writing && project) {
            if (project.completed || project.repetitionRule != null || project.dropDate != null ||
                project.effectiveDropDate != null) return false
            if (typeof Project !== 'undefined' && Project.Status && project.status != null &&
                (project.status === Project.Status.Done || project.status === Project.Status.Dropped)) return false
        }
        const parent = t.parent
        if ((parent && parent.project === null ? key(parent) : null) !== present(row.parent)) return false
        let depth = 0
        for (let cursor = t; cursor; cursor = cursor.parent) {
            if (++depth > \#(PlanPolicy.maxDepth + 1) || isPast(cursor)) return false
            if (writing && (cursor.completed !== false || cursor.dropDate != null ||
                            cursor.repetitionRule != null)) return false
            if (cursor.project != null) break
        }
        return true
    }
    """#
}

struct OmniAction: Encodable, Sendable {
    enum Kind: String, Encodable, Sendable { case view, append, drop, deferred, sequence, autoComplete }
    enum Limits {
        static let noteBytes = 64 * 1024
        static let responseBytes = noteBytes * 6 + OmniFocusScript.outputLimit
    }
    static let restricted = Problem("仅支持可编辑的普通任务。重复任务、历史实例和已关闭项目请在 OmniFocus 中处理。")
    static let unsupported = Problem("当前任务不支持此操作，请刷新或在 OmniFocus 中处理。")
    static let stale = Problem("任务或关联已变化，未提交修改。请刷新后重新核对。")
    static let uncertain = "写入结果未能核实。请手动刷新 OmniFocus 后核对，勿重复提交。"
    let target: OmniTarget
    let kind: Kind
    private(set) var originalDate: Date?
    private(set) var newDate: Date?
    private(set) var originalFlag: Bool?
    private(set) var address: String?
    private(set) var execution: ExecutionRoute?

    @MainActor init(item: PlanItem, store: PlanStore, kind: Kind, date: Date? = nil, execution: ExecutionRoute? = nil) throws {
        let index = try OmniTarget.Index(store)
        self.target = try index.target(item, writing: kind != .view)
        self.kind = kind
        if let execution {
            guard kind == .drop, execution.source?.id == target.project, execution.destination == execution.source else {
                throw Self.restricted
            }
            try execution.verify(index.catalog)
            self.execution = execution
        }
        guard let capabilities = index.catalog.capabilities, date == nil || kind == .deferred else { throw Self.unsupported }
        let meta = index.catalog.taskMeta?[target.id]
        switch kind {
        case .view:
            guard capabilities.supports(.notes) else { throw Self.unsupported }
        case .append:
            guard capabilities.canAppend, let key = item.key,
                  let link = store.taskLinks.items.first(where: { $0.remoteID == item.remoteID && $0.key == key }),
                  try store.linkedTask(for: link) == item else { throw Self.stale }
            address = TaskBacklink(key: key, id: link.id).address
        case .drop:
            guard capabilities.supports(.drop), !target.group else { throw Self.restricted }
        case .deferred:
            let date = try date.map(OmniAutomation.Clock.normalized)
            guard let meta, capabilities.supports(.deferred), meta.deferDate != date else { throw Self.unsupported }
            if let date, [item.due, meta.effectiveDueDate].compactMap({ $0 }).contains(where: { date > $0 }) {
                throw PlanDeadline.exceeded
            }
            originalDate = meta.deferDate
            newDate = date
        case .sequence:
            guard target.group, let meta, capabilities.supports(.sequential) else { throw Self.unsupported }
            originalFlag = meta.sequential
        case .autoComplete:
            guard target.group, capabilities.supports(.autoComplete), let value = meta?.completedByChildren
            else { throw Self.unsupported }
            originalFlag = value
        }
    }

    /// Only the requested property may change. Re-read the native value
    /// inside the script before asking Swift to verify the fresh snapshot.
    static let expression = #"""
    function action(request) {
        const fail = failure => JSON.stringify({failure})
        \#(OmniTarget.checks)
        \#(ExecutionRoute.script)
        const row = request.target, op = request.kind
        let started = false
        try {
            const t = lookup(row.id)
            if (!resolve(t, row, op !== 'view')) return fail('stale')
            if (request.execution != null && (op !== 'drop' ||
                !executionProject(t.containingProject, request.execution.source))) return fail('stale')
            const result = () => JSON.stringify({id:row.id,kind:op})
            if (op === 'view' || op === 'append') {
                const value = t.note
                if (typeof value !== 'string' || value.length > \#(Limits.noteBytes) ||
                    encodeURIComponent(value).replace(/%[0-9a-f]{2}/ig,'x').length > \#(Limits.noteBytes)) return fail('limit')
                if (op === 'view') return JSON.stringify({id:row.id,kind:op,body:value})
                const url = request.address
                if (typeof url !== 'string' || !url.length || typeof t.appendStringToNote !== 'function')
                    return fail('invalid')
                if (value.includes(url)) return result()
                const suffix = (value.length && !value.endsWith('\\n') ? '\\n' : '') + url
                if (encodeURIComponent(value + suffix).replace(/%[0-9a-f]{2}/ig,'x').length > \#(Limits.noteBytes))
                    return fail('limit')
                started = true
                t.appendStringToNote(suffix)
                return t.note === value + suffix ? result() : fail('partial')
            }
            if (op === 'drop') {
                if (row.group || typeof t.drop !== 'function' ||
                    (t.parent && t.parent.completedByChildren !== false)) return fail('invalid')
                started = true
                t.drop(false)
                return t.dropDate != null ? result() : fail('partial')
            }
            if (op === 'deferred') {
                const after = present(request.newDate)
                if (t.deferDate === undefined || millis(t.deferDate) !== present(request.originalDate) ||
                    (after != null && !withinDeadline(t, after))) return fail('stale')
                started = true
                t.deferDate = after == null ? null : new Date(after)
                return millis(t.deferDate) === after ? result() : fail('partial')
            }
            if (!row.group || typeof request.originalFlag !== 'boolean') return fail('invalid')
            const next = !request.originalFlag
            if (op === 'sequence' && t.sequential === request.originalFlag) {
                started = true
                t.sequential = next
                return t.sequential === next ? result() : fail('partial')
            }
            if (op === 'autoComplete' && t.completedByChildren === request.originalFlag) {
                if (next && !t.children.some(child => child.completed === false && child.effectiveDropDate == null))
                    return fail('invalid')
                started = true
                t.completedByChildren = next
                return t.completedByChildren === next && !t.completed ? result() : fail('partial')
            }
            return fail('stale')
        } catch (_) { return fail(started ? 'partial' : 'invalid') }
    }
    """#

    struct Reply: Decodable {
        let id, kind, body: String?
    }

    func send(transport: @escaping OmniTaskWriter.Transport) async throws -> String? {
        let input = try OmniAutomation.Clock.encode(self)
        let output = try await OmniAutomation.perform { try transport(input) }
        guard output.count <= Limits.responseBytes else { throw Self.unsupported }
        struct Failure: Decodable { let failure: String }
        if let fault = try? JSONDecoder().decode(Failure.self, from: output) {
            guard OmniReceiptEnvelope.matches(output, fields: OmniWritePolicy.one),
                  let obj = try JSONSerialization.jsonObject(with: output) as? [String: Any],
                  obj.count == OmniWritePolicy.one else { throw Self.unsupported }
            switch fault.failure {
            case "stale": throw TaskNotCreated(Self.stale.message)
            case "permission", "unavailable": throw TaskNotCreated("请核对 OmniFocus 及自动化授权。")
            case "limit": throw TaskNotCreated("备注超过安全读取上限，未修改。请在 OmniFocus 中查看。")
            case "invalid": throw TaskNotCreated(Self.unsupported.message)
            default: throw Self.unsupported
            }
        }
        let expected: Set<String> = kind == .view ? ["id", "kind", "body"] : ["id", "kind"]
        // A read-only note can contain colons. Mutation replies contain only
        // a validated identifier and a fixed operation name.
        guard kind == .view || OmniReceiptEnvelope.matches(output, fields: expected.count),
              let object = try JSONSerialization.jsonObject(with: output) as? [String: Any],
              Set(object.keys) == expected else { throw Self.unsupported }
        let reply = try JSONDecoder().decode(Reply.self, from: output)
        guard reply.id == target.id, reply.kind == kind.rawValue, (reply.body != nil) == (kind == .view),
              (reply.body?.utf8.count ?? .zero) <= Limits.noteBytes else { throw Self.unsupported }
        return reply.body
    }

    func validateReadback(_ snapshot: OmniSnapshot) throws {
        let catalog = snapshot.catalog
        try execution?.verify(catalog)
        guard let row = snapshot.items.first(where: { $0.id == target.id }),
              row.project?.id == target.project, catalog.parents[target.id] == target.parent,
              row.status == (kind == .drop ? .dropped : .open),
              catalog.parents.values.contains(target.id) == target.group,
              let state = catalog.completionStates?[target.id], !state.past, !state.repeating,
              let modified = state.modified, modified >= target.modified,
              !OmniCompletionAccess(enabled: true, catalog: catalog).belongsToSeries(target.id)
        else { throw Self.stale }
        let meta = catalog.taskMeta?[target.id]
        switch kind {
        case .view: throw Self.unsupported
        case .append, .drop: break
        case .deferred: guard meta != nil, meta?.deferDate == newDate else { throw Self.stale }
        case .sequence: guard let before = originalFlag, meta?.sequential == !before else { throw Self.stale }
        case .autoComplete: guard let before = originalFlag, meta?.completedByChildren == !before else { throw Self.stale }
        }
    }

    @MainActor func verify(in store: PlanStore) throws -> PlanItem {
        guard let item = store.items.first(where: { !$0.missing && $0.remoteID == target.id }),
              item.project?.id == target.project, store.catalog?.parents[target.id] == target.parent,
              let catalog = store.catalog, try store.preferences.workScope.resolve(catalog: catalog).includes(item)
        else { throw Self.stale }
        if kind == .append {
            guard let key = item.key, let link = store.taskLinks.items.first(where: { $0.remoteID == target.id && $0.key == key }),
                  TaskBacklink(key: key, id: link.id).address == address else { throw Self.stale }
        }
        return item
    }
}
