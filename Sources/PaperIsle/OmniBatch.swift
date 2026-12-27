import Foundation
import IsleCore
import OSLog

struct OmniBatch: Identifiable {
    typealias Choice = (item: PlanItem, day: Date)
    enum Policy {
        static let limit = 100
        static let limitError = Problem("每批最多 \(limit) 项，且不能超过桥接输入上限。请缩小选择范围。")
        static let stale = Problem("计划、权限或时区已变化，请重新生成预览。")
        static let blocked = Problem("仅支持有独立计划日的未完成普通叶子任务，且目标日必须不同。")
        static let conflict = Problem("外部预检冲突，本批未写入。请刷新并核对任务。")
        static let unknown = "本批结果未全部核实，请手动刷新并核对。不要重复提交。"
    }
    enum State: String, Codable, Sendable {
        case verified, untouched, unknown
        var label: String {
            switch self {
            case .verified: "已核实"
            case .untouched: "未执行"
            case .unknown: "结果未知"
            }
        }
    }
    struct Entry: Identifiable, Equatable, Encodable {
        let item: PlanItem
        let target: OmniTarget
        let original: Date
        let desired: Date
        let due: Date?
        var id: UUID { item.id }
        // Never send names, paths, local overrides, notes or document keys.
        private enum CodingKeys: CodingKey { case target, original, desired, due }

        init(_ choice: Choice, index: OmniTarget.Index, zone: TimeZone) throws {
            let (item, day) = choice
            try PlanPolicy.validateDate(day)
            let target = try index.target(item)
            guard !target.group, index.catalog.capabilities?.supports(.planned) == true,
                  let original = index.catalog.plannedDates?[target.id],
                  PlanPolicy.calendar.startOfDay(for: original) == item.remotePlan,
                  PlanPolicy.calendar.startOfDay(for: day) == day,
                  !PlanPolicy.calendar.isDate(original, inSameDayAs: day) else { throw Policy.blocked }
            let desired = try OmniAutomation.Clock.normalized(GanttMove.preservingTime(original, on: day, in: zone))
            for due in [item.due, index.catalog.taskMeta?[target.id]?.effectiveDueDate].compactMap({ $0 })
                where desired > due { throw PlanDeadline.exceeded }
            self.item = item
            self.target = target
            self.original = original
            self.desired = desired
            self.due = item.due
        }
    }

    let id = UUID()
    let version: UUID
    let zone: TimeZone
    let entries: [Entry]
    let excluded: [(item: PlanItem, reason: String)]
    private let filter: PlanFilter

    @MainActor init(choices: [Choice], filter: PlanFilter, store: PlanStore) throws {
        guard !choices.isEmpty, choices.count <= PlanPolicy.maxRemote else { throw Policy.limitError }
        version = store.generation
        zone = .current
        self.filter = filter
        try store.checkRevision(version)
        let index = try OmniTarget.Index(store)
        let scope = try DayRoutineModel.inScopeItems(store.items, catalog: store.catalog,
            preferences: store.preferences, filter: filter)
        let allowed = Set(scope.items.map(\.id))
        var seen = Set<UUID>()
        var valid = [Entry](), skipped = [(PlanItem, String)]()
        for choice in choices {
            let item = choice.item
            guard seen.insert(item.id).inserted, allowed.contains(item.id),
                  index.current[item.id] == item else { throw Policy.stale }
            do { valid.append(try Entry(choice, index: index, zone: zone)) }
            catch let reason as Problem { skipped.append((item, reason.message)) }
        }
        entries = valid
        excluded = skipped
    }

    @MainActor func selected(_ ids: Set<UUID>, store: PlanStore) throws -> [Entry] {
        guard !ids.isEmpty, ids.count <= Policy.limit else { throw Policy.limitError }
        guard store.generation == version, TimeZone.current == zone else { throw Policy.stale }
        let chosen = entries.filter { ids.contains($0.id) }
        guard chosen.count == ids.count else { throw Policy.stale }
        let check = try Self(choices: chosen.map { ($0.item, PlanPolicy.calendar.startOfDay(for: $0.desired)) },
                             filter: filter, store: store)
        guard check.entries == chosen && check.excluded.isEmpty else { throw Policy.stale }
        return chosen
    }

    /// All preflight checks finish before any setter runs. An exception after
    /// entering a setter cannot prove the value stayed unchanged.
    static let expression = #"""
    function move(rows) {
        \#(OmniTarget.checks)
        let attempted = 0, applied = 0
        const reply = () => JSON.stringify({attempted, applied})
        function valid(task, entry) {
            if (entry.target.group !== false || !resolve(task, entry.target, true)) return false
            const after = entry.desired
            return withinDeadline(task, after) && Number.isSafeInteger(entry.original) && entry.original !== after &&
                millis(task.plannedDate) === entry.original && millis(task.dueDate) === present(entry.due)
        }
        try {
            if (!Array.isArray(rows) || !rows.length || rows.length > \#(Policy.limit)) return reply()
            const seen = new Set()
            for (const entry of rows) {
                const id = entry.target.id
                if (seen.has(id) || !valid(lookup(id),entry)) return reply()
                seen.add(id)
            }
            for (const entry of rows) {
                const task = lookup(entry.target.id)
                if (!valid(task,entry)) return reply()
                ++attempted
                task.plannedDate = new Date(entry.desired)
                if (millis(task.plannedDate) !== entry.desired) return reply()
                ++applied
            }
        } catch (_) {}
        return reply()
    }
    """#

    struct Receipt: Decodable {
        let attempted, applied: Int
        static func checked(_ bytes: Data, count: Int) throws -> Self {
            guard (OmniWritePolicy.one...Policy.limit).contains(count), bytes.count <= OmniFocusScript.outputLimit,
                  let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  OmniReceiptEnvelope.matches(bytes, fields: object.count) else {
                throw Policy.stale
            }
            if object.count == OmniWritePolicy.one, let failure = object["failure"] as? String,
               ["permission", "unavailable"].contains(failure) {
                throw TaskNotCreated("无法访问 OmniFocus，本批未提交。")
            }
            guard Set(object.keys) == ["attempted", "applied"] else { throw Policy.stale }
            let value = try JSONDecoder().decode(Self.self, from: bytes)
            guard (0...count).contains(value.attempted), (0...value.attempted).contains(value.applied),
                  value.attempted - value.applied <= OmniWritePolicy.one else { throw Policy.stale }
            return value
        }
    }

    struct Outcome {
        let states: [UUID: State]
        var verified: Int { states.values.filter { $0 == .verified }.count }
        var complete: Bool { !states.isEmpty && verified == states.count }
    }

    @MainActor func submit(ids: Set<UUID>, store: PlanStore, sync: OmniRefreshController,
                          preferences: () -> ExtensionPreferences, reader: OmniPlanReader = .init(),
                          transport: @escaping OmniTaskWriter.Transport = {
        try OmniFocusScript.run($0, source: OmniTaskWriteScript.program(expression))
    }, links: () throws -> [TaskLink]) async throws -> Outcome {
        let consent = preferences()
        let permit = sync.permit
        guard OmniPlanSync.Trigger.manual.permitted(consent) else { throw ExtensionPreferences.unavailable }
        let rows = try selected(ids, store: store)
        let bytes = try OmniAutomation.Clock.encode(rows, limitError: Policy.limitError)
        try Task.checkCancellation()
        try sync.beginWrite(.editor, operation: .batch, items: rows.map(\.item), store: store)
        defer { sync.endWrite() }
        OmniWritePolicy.log.info("Batch schedule preflight count=\(rows.count, privacy: .public)")
        var receipt: Receipt?
        do {
            let output = try await permit.scoped { try await OmniAutomation.perform(.taskWrite) { try transport(bytes) } }
            receipt = try Receipt.checked(output, count: rows.count)
        } catch let rejected as TaskNotCreated { throw rejected }
        catch { OmniWritePolicy.log.error("Batch response unavailable, no replay") }
        if receipt?.attempted == .zero { throw Policy.conflict }

        var verifiedIndex: OmniTarget.Index?
        do {
            guard permit.current, consent.sameOmniSettings(as: preferences()), zone == TimeZone.current else { throw Policy.stale }
            try store.checkRevision(version)
            _ = try await OmniPlanSync.run(.manual, store: store, preferences: preferences, reader: reader,
                                           verifyingWrite: true, permit: permit, validateReadback: { snapshot in
                // The host can return an older replica after a successful
                // setter. Never install that snapshot over a newer baseline.
                guard let states = snapshot.catalog.completionStates, rows.allSatisfy({ row in
                    guard let modified = states[row.target.id]?.modified else { return false }
                    return modified >= row.target.modified
                }) else { throw Policy.stale }
            }, links: links)
            verifiedIndex = try OmniTarget.Index(store)
        } catch { OmniWritePolicy.log.error("Batch readback unavailable") }

        let repeatingProjects = Set(verifiedIndex?.catalog.projects.compactMap { $0.repeating == true ? $0.id : nil } ?? [])
        var states = [UUID: State]()
        for (offset, row) in rows.enumerated() {
            if let receipt, offset >= receipt.attempted { states[row.id] = .untouched; continue }
            states[row.id] = .unknown
            guard let receipt, offset < receipt.applied, let index = verifiedIndex,
                  let item = index.current[row.id], let target = try? index.target(item),
                  target.id == row.target.id, target.parent == row.target.parent,
                  target.project == row.target.project, !target.group,
                  target.project.map({ !repeatingProjects.contains($0) }) ?? true,
                  index.catalog.plannedDates?[target.id] == row.desired, item.due == row.due,
                  item.planned == PlanPolicy.calendar.startOfDay(for: row.desired) else { continue }
            states[row.id] = .verified
        }
        let outcome = Outcome(states: states)
        if outcome.complete { sync.wroteVerified() }
        else {
            sync.recordBatch(states)
            sync.wroteTask(.needsRefresh(Policy.unknown))
        }
        OmniWritePolicy.log.info("Batch schedule verified count=\(outcome.verified, privacy: .public)")
        return outcome
    }
}
