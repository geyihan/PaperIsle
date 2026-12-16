import Combine
import Foundation
import IsleCore
import OSLog

enum PlanArchivePolicy: LocalArchivePolicy {
    static let file = "plans.json"
    static let legacy = 1, weekly = 2, schema = 3, reviewSchema = 4
    static let outlineSchema = 5, syncedOutlineSchema = 6
    static let maxProjectDocuments = PlanPolicy.maxItems
    static let maxBytes = 32 * Policy.mebibyte
    static let log = Logger(subsystem: Policy.subsystem, category: "plans")
    static let unavailable = Problem("本机计划记录无法读取。原文件已保留，请检查后重新载入。")
    static let stale = Problem("计划记录已变化，请重新载入后再操作。")
    static let failed = Problem("计划未保存，请检查本机目录权限和磁盘空间。")
    static let full = Problem("本机计划已达容量上限，请先清理不需要的计划或 OmniFocus 缓存。")
    static let duplicateSource = Problem("这条 Markdown 待办已经加入计划。")
    static let invalidSync = Problem("OmniFocus 数据或任务关联不完整，已保留上次结果。")
    static let unknownProject = Problem("找不到对应的 OmniFocus 项目，无法保存关联。")
    static let tooManyDocuments = Problem("项目文档关联总数已达上限。请先移除不再使用的关联。")
    static let remoteOnly = Problem("OmniFocus 任务仅支持修改本机排期、临时标记和备注。")
    static let reason = Problem("请填写单行改期原因，最多 \(PlanPolicy.maxReason) 个字符。")
    static let historyFull = Problem("此任务已达到 \(PlanPolicy.maxMoves) 条日期变更记录，不能继续手动改期。已有历史保留。")
    static let pendingAssignment = Problem("这项任务有待处理的排期，请先在“下周排期”中应用或撤回。")
    static let cannotToggle = Problem("请在任务详情中恢复已取消的任务。")
    static let rescheduled = "重新排期"
    static let remoteMove = "OmniFocus 计划日期变更"
    static let firstPosition = 1
    static func badRecord(_ position: Int, error: Error) -> Problem {
        let detail = (error as? Problem)?.message ?? invalidSync.message
        return Problem("OmniFocus 第 \(position) 条任务未通过校验。\(detail)本次未更新任何计划。")
    }
}

/// The planner owns its local timeline. Document links have a separate,
/// authoritative archive and are joined to the live plan by exact task ID.
@MainActor
final class PlanStore: ObservableObject {
    private typealias Config = PlanArchivePolicy
    private typealias File = LocalArchiveFile<Config>
    private enum Operation: String {
        case save, remove, configure, merge, clearRemote, saveWeek, deleteWeek, reschedule, projectDocument
    }

    private struct MarkdownSource: Hashable {
        let key: EntryKey
        let line: Int
        let text: String
        let heading: String?

        init(key: EntryKey, source: PlanMarkdown) {
            self.key = key
            line = source.line
            text = source.text
            heading = source.heading
        }
    }

    private struct Archive: Codable {
        let schema: Int
        var items: [PlanItem]
        let preferences: PlanPreferences
        let lastSync: Date?
        let weeks: [WeekSnapshot]?
        let catalog: OmniCatalog?
        let projectDocuments: [String: [EntryKey]]?

        init(items: [PlanItem] = [], preferences: PlanPreferences = .init(), lastSync: Date? = nil,
             weeks: [WeekSnapshot], catalog: OmniCatalog?, projectDocuments: [String: [EntryKey]] = [:]) {
            // Old clients must reject archives with a catalog. Require both collections
            // even when empty so a truncated history or document map cannot pass as empty.
            if items.contains(where: { $0.localParentID != nil }) {
                // Prevent a pre-outline client from silently dropping every edge on save.
                schema = catalog == nil ? Config.outlineSchema : Config.syncedOutlineSchema
            } else if catalog == nil {
                schema = weeks.isEmpty ? Config.legacy : Config.weekly
            } else {
                // Older versions cannot round-trip a separate occurrence identity.
                schema = items.contains { $0.reviewID != nil } ? Config.reviewSchema : Config.schema
            }
            self.weeks = schema == Config.legacy ? nil : weeks
            self.catalog = catalog
            self.projectDocuments = catalog == nil ? nil : projectDocuments
            self.items = items
            self.preferences = preferences
            self.lastSync = lastSync
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let schema = try fields.decode(Int.self, forKey: .schema)
            let catalog: OmniCatalog?
            let documents: [String: [EntryKey]]
            if schema == Config.schema || schema == Config.reviewSchema || schema == Config.syncedOutlineSchema {
                catalog = try fields.decode(OmniCatalog.self, forKey: .catalog)
                documents = try fields.decode([String: [EntryKey]].self, forKey: .projectDocuments)
            } else {
                guard !fields.contains(.catalog), !fields.contains(.projectDocuments) else { throw Config.unavailable }
                catalog = nil
                documents = [:]
            }
            var weeks = [WeekSnapshot]()
            switch schema {
            case Config.legacy:
                guard !fields.contains(.weeks) else { throw Config.unavailable }
            case Config.weekly, Config.schema, Config.reviewSchema, Config.outlineSchema, Config.syncedOutlineSchema:
                var records = try fields.nestedUnkeyedContainer(forKey: .weeks)
                guard catalog != nil || schema == Config.outlineSchema || !records.isAtEnd,
                      (records.count ?? .zero) <= WeekPolicy.maxWeeks else { throw WeekPolicy.invalid }
                var count = 0
                while !records.isAtEnd {
                    guard weeks.count < WeekPolicy.maxWeeks else { throw WeekPolicy.full }
                    let week = try records.decode(WeekSnapshot.self)
                    count += week.entries.count
                    guard count <= WeekPolicy.maxEntries else { throw WeekPolicy.full }
                    weeks.append(week)
                }
            default: throw Config.unavailable
            }
            let preferences = try fields.decode(PlanPreferences.self, forKey: .preferences)
            let lastSync = try fields.decodeIfPresent(Date.self, forKey: .lastSync)
            var rows = try fields.nestedUnkeyedContainer(forKey: .items)
            guard (rows.count ?? .zero) <= PlanPolicy.maxItems else { throw Config.full }
            var items = [PlanItem]()
            while !rows.isAtEnd {
                guard items.count < PlanPolicy.maxItems else { throw Config.full }
                items.append(try rows.decode(PlanItem.self))
            }
            self.init(items: items, preferences: preferences, lastSync: lastSync, weeks: weeks,
                      catalog: catalog, projectDocuments: documents)
            guard self.schema == schema else { throw Config.unavailable }
            try validate()
            if schema == Config.schema { self = try separatingLegacyReviews() }
        }

        /// An old snapshot may refer to any past use of the active task ID.
        /// Without a witnessed rollover, never guess which copy it belongs to.
        /// Keep migration in memory until the next normal validated commit.
        private func separatingLegacyReviews() throws -> Archive {
            let sources = WeekIdentities.series(in: items)
            guard !sources.isEmpty, let catalog, let weeks, let projectDocuments else { return self }
            let captured = Set(weeks.flatMap { $0.entries.map(\.id) })
            var migrated = items
            WeekIdentities.mark(&migrated, sources: sources)
            var detached = 0
            for index in migrated.indices where captured.contains(migrated[index].id) {
                guard let id = migrated[index].remoteID, sources.contains(id) else { continue }
                // Deterministic on every reload. Flip a random byte, leaving
                // the UUID version and variant intact, and reject collisions.
                var bytes = migrated[index].id.uuid
                bytes.0 = ~bytes.0
                let identity = UUID(uuid: bytes)
                guard !captured.contains(identity) else { throw Config.invalidSync }
                migrated[index].reviewID = identity
                detached += 1
            }
            let result = Archive(items: migrated, preferences: preferences, lastSync: lastSync,
                                 weeks: weeks, catalog: catalog, projectDocuments: projectDocuments)
            try result.validate()
            Config.log.info("Separated legacy recurring review identities, uncertain \(detached, privacy: .public)")
            return result
        }

        func validate() throws {
            guard items.count <= PlanPolicy.maxItems else { throw Config.full }
            try PlanPolicy.validateDate(lastSync)
            try preferences.validate()
            if let weeks {
                guard weeks.count <= WeekPolicy.maxWeeks,
                      weeks.reduce(0, { $0 + $1.entries.count }) <= WeekPolicy.maxEntries else { throw WeekPolicy.full }
                var keys = Set<String>()
                for week in weeks {
                    try WeekPolicy.validate(week.start)
                    try week.notes.validate()
                    guard keys.insert(week.id).inserted else { throw WeekPolicy.invalid }
                }
            }
            var ids = Set<UUID>(), remote = Set<String>(), sources = Set<MarkdownSource>()
            for item in items {
                try item.validate()
                guard ids.insert(item.id).inserted else { throw Config.stale }
                var target = item.original
                for move in item.moves {
                    guard item.original != nil, target == move.from, move.to != move.from else {
                        throw Config.unavailable
                    }
                    target = move.to
                }
                guard target == item.planned else { throw Config.unavailable }
                if let id = item.remoteID {
                    guard lastSync != nil, remote.insert(id).inserted else { throw Config.invalidSync }
                }
                if let key = item.key, let markdown = item.markdown {
                    guard sources.insert(.init(key: key, source: markdown)).inserted else {
                        throw Config.duplicateSource
                    }
                }
            }
            guard catalog != nil || !items.contains(where: { $0.reviewID != nil }) else {
                throw Config.invalidSync
            }
            try LocalTaskTree.check(items)
            try WeekIdentities.validate(items)
            if let catalog {
                guard lastSync != nil, let projectDocuments else { throw Config.invalidSync }
                try catalog.validate(items: items)
                // A temporarily absent project keeps its links by ID, never by name.
                var remaining = Config.maxProjectDocuments
                for (id, keys) in projectDocuments {
                    guard TaskLinkPolicy.validID(id), !keys.isEmpty else { throw Config.invalidSync }
                    guard keys.count <= remaining else { throw Config.tooManyDocuments }
                    guard Set(keys).count == keys.count else { throw Config.invalidSync }
                    remaining -= keys.count
                }
            }
        }
    }

    private let home: URL
    private var baseline: Data?
    let taskLinks: TaskLinkStore
    let syncActivity = OmniSyncActivity()
    @Published private(set) var generation = UUID()
    @Published private(set) var items = [PlanItem]()
    @Published private(set) var weeks = [WeekSnapshot]()
    @Published private(set) var preferences = PlanPreferences()
    @Published private(set) var lastSync: Date?
    @Published private(set) var catalog: OmniCatalog?
    @Published private(set) var projectDocuments = [String: [EntryKey]]()
    @Published private(set) var issue: String?

    init(home: URL = Desktop.home) {
        self.home = home
        taskLinks = TaskLinkStore(home: home)
        reload()
    }

    private func readArchive() throws -> (Archive, Data?) {
        let bytes = try File(home: home).read()
        let archive = try bytes.map { try JSONDecoder().decode(Archive.self, from: $0) } ?? Archive(weeks: [], catalog: nil)
        return (archive, bytes)
    }

    func reload() {
        taskLinks.reload()
        do {
            var (snapshot, bytes) = try readArchive()
            // Reopening a view with the exact same file must not invalidate a
            // running read. Recovery from an earlier read error still installs.
            if issue == nil, baseline == bytes {
                reconcileTaskLinks()
                return
            }
            syncActivity.clear()
            ExistingTaskLink.project(taskLinks.items, onto: &snapshot.items)
            install(snapshot, baseline: bytes)
            issue = nil
            Config.log.info("Loaded planner, count \(snapshot.items.count, privacy: .public)")
        } catch {
            baseline = nil
            issue = Config.unavailable.message
            Config.log.error("Cannot load planner archive, preserving previous snapshot and blocking writes")
        }
    }

    /// A link edit is a single-file commit. Rebuild the dependent views
    /// without advancing the sync timestamp or changing historical reports.
    func reconcileTaskLinks() {
        var current = items
        ExistingTaskLink.project(taskLinks.items, onto: &current)
        guard current != items else { return }
        generation = UUID()
        items = current
    }

    /// Preserve the last successful import across unrelated local edits.
    private func snapshot(items: [PlanItem]? = nil, preferences: PlanPreferences? = nil,
                          weeks: [WeekSnapshot]? = nil, documents: [String: [EntryKey]]? = nil) -> Archive {
        Archive(items: items ?? self.items, preferences: preferences ?? self.preferences, lastSync: lastSync,
                weeks: weeks ?? self.weeks, catalog: catalog, projectDocuments: documents ?? projectDocuments)
    }

    func configure(_ preferences: PlanPreferences) throws {
        guard issue == nil else { throw Config.unavailable }
        try preferences.validate()
        try publish(snapshot(preferences: preferences), operation: .configure)
    }

    func save(_ item: PlanItem, replacing original: PlanItem?, reason: String = "") throws {
        guard issue == nil else { throw Config.unavailable }
        try WeekSchedule.checkReason(reason)
        try PlanPolicy.validateDate(item.planned)
        var next = items
        var updated = item
        if let parentID = item.localParentID, parentID != original?.localParentID {
            guard item.origin == .local, let parent = items.first(where: { $0.id == parentID }),
                  parent.origin == .local, item.id != parent.id else { throw LocalTaskTree.Rule.invalid }
            guard LocalTaskTree.open(parent.status) else { throw LocalTaskTree.Rule.inactive }
            guard parent.project?.id == item.project?.id else { throw LocalTaskTree.Rule.project }
        }
        if let original {
            guard let index = items.firstIndex(where: { $0.id == item.id }), items[index] == original,
                  original.origin == item.origin, original.original == item.original,
                  original.moves == item.moves, original.markdown == item.markdown,
                  original.origin != .markdown || original.key == item.key else { throw Config.stale }
            if original.origin == .omniFocus {
                var allowed = original
                allowed.planned = item.planned
                allowed.note = item.note
                allowed.extra = item.extra
                guard allowed == item else { throw Config.remoteOnly }
            }
            try schedule(&updated, previous: original.planned, reason: reason.clean, at: Date())
            next[index] = updated
        } else {
            guard items.count < PlanPolicy.maxItems else { throw Config.full }
            guard item.origin != .omniFocus else { throw Config.remoteOnly }
            guard item.original == nil, item.moves.isEmpty else { throw Config.stale }
            try schedule(&updated, previous: nil, reason: reason.clean, at: Date())
            if updated.localParentID == nil { next.insert(updated, at: .zero) }
            else { next.append(updated) }
        }
        try publish(snapshot(items: next), operation: .save)
        if item.localParentID != original?.localParentID {
            Config.log.info("Saved local task hierarchy, nested=\(item.localParentID != nil)")
        }
    }

    private func checkWeek(_ start: Date, version: UUID) throws {
        guard issue == nil else { throw Config.unavailable }
        guard generation == version else { throw Config.stale }
        try WeekPolicy.validate(start)
    }

    /// An external writer may have committed an unrelated change. Compare the
    /// draft against both revisions before replacing the in-memory baseline.
    func reloadWeek(start: Date, notes: WeekNotes, draft: WeekScheduleDraft, version: UUID,
                    omniEnabled: Bool = false) throws -> WeekNotes {
        try checkWeek(start, version: version)
        do {
            try notes.validate()
            try WeekSchedule.checkReason(draft.reason)
            var (latest, bytes) = try readArchive()
            let previous = weeks.first { $0.start == start }
            let saved = latest.weeks?.first { $0.start == start }
            if previous != nil, saved == nil, notes != previous?.notes { throw WeekPolicy.noteConflict }
            let merged = try notes.merging(original: previous?.notes ?? WeekNotes(), latest: saved?.notes ?? WeekNotes())
            let affected = draft.selected.union(draft.changes.keys)
            if !affected.isEmpty {
                // Compare both schedules with the same set of local links.
                // Neither a legacy embedded source nor a link edit is a move.
                ExistingTaskLink.project(taskLinks.items, onto: &latest.items)
                let original = Dictionary(uniqueKeysWithValues: items.compactMap { item in
                    affected.contains(item.id) ? (item.id, item) : nil
                })
                guard original.count == affected.count,
                      latest.items.lazy.filter({ original[$0.id] == $0 }).count == affected.count
                else { throw WeekPolicy.taskConflict }
                let board = try WeekSchedule(items: latest.items, start: start, workScope: latest.preferences.workScope,
                                             catalog: omniEnabled ? latest.catalog : nil)
                _ = try board.preview(draft)
            }
            if bytes != baseline { syncActivity.clear() }
            taskLinks.reload()
            ExistingTaskLink.project(taskLinks.items, onto: &latest.items)
            install(latest, baseline: bytes)
            Config.log.info("Reloaded weekly draft with \(affected.count, privacy: .public) pending tasks")
            return merged
        } catch {
            Config.log.warning("Weekly reload rejected, previous revision and draft retained")
            throw error as? Problem ?? Config.unavailable
        }
    }

    /// A saved review and its immediately preceding saved week are the only
    /// historical inputs. Never substitute the calendar's live comparison.
    func weekReport(start: Date, version: UUID, omniEnabled: Bool = false) throws -> WeekReportInput {
        try checkWeek(start, version: version)
        guard let week = weeks.first(where: { $0.start == start }) else { throw WeekPolicy.notSaved }
        try checkRevision(version)
        let prior = WeekPolicy.shift(start, by: WeekPolicy.prior)
        return WeekReportInput(week: week, previous: weeks.first { $0.start == prior }, items: items,
                               workScope: preferences.workScope, catalog: omniEnabled ? catalog : nil)
    }

    func checkRevision(_ version: UUID) throws {
        guard issue == nil else { throw Config.unavailable }
        guard version == generation, try File(home: home).read() == baseline else {
            Config.log.warning("Rejected an operation on an outdated plan archive")
            throw Config.stale
        }
    }

    /// Observe before checking the baseline to cover changes between opening
    /// a preview and starting its task. This never reloads or writes the plan.
    func monitorRevision(_ version: UUID) async throws {
        try await File.monitor(home: home, allowMissing: baseline == nil) {
            try checkRevision(version)
        }
    }

    /// An undo belongs to exactly one successful write, never to a later edit
    /// of the same task. Retain the original completion timestamp as well.
    struct FollowUpUndo {
        fileprivate let before: PlanItem
        fileprivate let after: PlanItem
        let version: UUID

        var id: UUID { before.id }
        var title: String { before.title }
    }

    func followUpItem(_ row: WeekFollowUp.Row, draft: WeekScheduleDraft, version: UUID) throws -> PlanItem {
        guard let item = row.current, item.reviewIdentity == row.id, item.origin == row.entry.origin,
              !item.missing, items.first(where: { $0.id == item.id }) == item else { throw Config.stale }
        guard !draft.contains(item.id) else { throw Config.pendingAssignment }
        try checkRevision(version)
        return item
    }

    @discardableResult
    func toggleFollowUp(_ row: WeekFollowUp.Row, draft: WeekScheduleDraft, version: UUID) throws -> FollowUpUndo {
        let item = try followUpItem(row, draft: draft, version: version)
        guard row.canToggle else { throw item.origin == .omniFocus ? Config.remoteOnly : Config.cannotToggle }
        let next = try PlanWorkflow.updating(item, status: item.status == .done ? .todo : .done)
        try save(next, replacing: item)
        Config.log.info("Weekly follow-up status saved")
        return FollowUpUndo(before: item, after: next, version: generation)
    }

    func undoFollowUp(_ token: FollowUpUndo, draft: WeekScheduleDraft) throws {
        guard !draft.contains(token.id) else { throw Config.pendingAssignment }
        try checkRevision(token.version)
        try save(token.before, replacing: token.after)
        Config.log.info("Weekly follow-up status restored")
    }

    func saveWeek(start: Date, notes: WeekNotes, version: UUID) throws {
        try checkWeek(start, version: version)
        try notes.validate()
        var updated = weeks
        if let index = updated.firstIndex(where: { $0.start == start }) {
            updated[index].notes = notes
        } else {
            var snapshot = try WeekSnapshot.capture(items: items, start: start, at: Date())
            snapshot.notes = notes
            updated.append(snapshot)
        }
        try publish(snapshot(weeks: updated), operation: .saveWeek)
    }

    func deleteWeek(start: Date, version: UUID) throws {
        try checkWeek(start, version: version)
        let updated = weeks.filter { $0.start != start }
        guard updated.count < weeks.count else { throw Config.stale }
        try publish(snapshot(weeks: updated), operation: .deleteWeek)
    }

    /// Validate the complete assignment before staging it. Snapshot and moves
    /// share a single compare-and-replace, including the cross-process guard.
    func reschedule(start: Date, changes: [UUID: Date], reason: String, version: UUID,
                    omniEnabled: Bool = false) throws {
        try checkWeek(start, version: version)
        let board: WeekSchedule
        let explanation: String
        do {
            board = try WeekSchedule(items: items, start: start, workScope: preferences.workScope,
                                     catalog: omniEnabled ? catalog : nil)
            explanation = try board.validate(changes: changes, reason: reason)
        } catch {
            Config.log.warning("Rejected weekly schedule before saving, count \(changes.count, privacy: .public)")
            throw error
        }
        guard let nextStart = board.days.first else { throw WeekPolicy.invalidStart }
        let timestamp = Date()
        var updated = items, history = weeks
        var leavingSource = false
        for index in updated.indices {
            guard let target = changes[updated[index].id], let previous = updated[index].planned else { continue }
            if previous < nextStart { leavingSource = true }
            updated[index].planned = target
            try schedule(&updated[index], previous: previous, reason: explanation, at: timestamp)
        }
        if leavingSource && !weeks.contains(where: { $0.start == start }) {
            history.append(try WeekSnapshot.capture(items: items, start: start, at: timestamp))
        }
        try publish(snapshot(items: updated, weeks: history), operation: .reschedule)
    }

    func remove(_ item: PlanItem) throws {
        guard issue == nil else { throw Config.unavailable }
        guard item.origin != .omniFocus else { throw Config.remoteOnly }
        guard let index = items.firstIndex(of: item) else { throw Config.stale }
        var next = items
        next.remove(at: index)
        var lifted = Int.zero
        for offset in next.indices where next[offset].localParentID == item.id {
            next[offset].localParentID = item.localParentID
            lifted += LocalTaskTree.Rule.rootDepth
        }
        try publish(snapshot(items: next), operation: .remove)
        if lifted > .zero { Config.log.info("Promoted local tasks after removal, count=\(lifted)") }
    }

    /// Owned by the open sync detail only. Keep original offsets so undo
    /// restores interleaved records without sorting or rewriting live tasks.
    struct MissingUndo {
        fileprivate let removed: [(offset: Int, item: PlanItem)]
        fileprivate let links: [TaskLink]
        let version: UUID
        var count: Int { removed.count }
    }

    func cleanMissing(_ preview: OmniMissingCleanup.Preview) throws -> MissingUndo {
        guard !preview.items.isEmpty else { throw OmniMissingCleanup.empty }
        guard preview.items.count <= items.count else { throw Config.stale }
        try checkRevision(preview.version)
        try taskLinks.checkRevision()
        let selected = Set(preview.items.map(\.id))
        let links = taskLinks.items
        let review = try OmniMissingCleanup.Review(items: items, weeks: weeks, links: links, version: generation)
        guard try review.preview(selection: selected).items == preview.items else { throw Config.stale }

        var retained = [PlanItem](), removed = [(offset: Int, item: PlanItem)]()
        for (offset, item) in items.enumerated() {
            if selected.contains(item.id) { removed.append((offset, item)) }
            else { retained.append(item) }
        }
        guard removed.count == preview.items.count else { throw Config.stale }
        try commitMissing(retained, version: preview.version)
        Config.log.info("Cleaned missing copies, count \(removed.count, privacy: .public)")
        return MissingUndo(removed: removed, links: links, version: generation)
    }

    func undoMissing(_ token: MissingUndo) throws {
        try checkRevision(token.version)
        try taskLinks.checkRevision()
        // A link for a removed task can change without projecting onto
        // any remaining plan row, so a plan revision alone is insufficient.
        guard token.links == taskLinks.items else { throw TaskLinkArchivePolicy.stale }
        var restored = [PlanItem](), remaining = items[...]
        restored.reserveCapacity(items.count + token.count)
        for (offset, item) in token.removed {
            let gap = offset - restored.count
            guard gap >= .zero, gap <= remaining.count else { throw Config.stale }
            restored.append(contentsOf: remaining.prefix(gap))
            remaining = remaining.dropFirst(gap)
            restored.append(item)
        }
        restored.append(contentsOf: remaining)
        try commitMissing(restored, version: token.version)
        Config.log.info("Restored missing copies, count \(token.count, privacy: .public)")
    }

    private func commitMissing(_ next: [PlanItem], version: UUID) throws {
        try Task.checkCancellation()
        let updated = snapshot(items: next)
        do {
            let lease = try OmniWriteCheckpoint(home: home).acquire()
            defer { withExtendedLifetime(lease) {} }
            guard try lease.pending() == nil else { throw OmniWritePolicy.pending }
            let data = try encoded(updated)
            let file = try File(home: home)
            // Link writers use this same directory lock. Keep their final
            // revision check and the plan compare-and-replace inseparable.
            try file.exclusively {
                try Task.checkCancellation()
                guard issue == nil, generation == version else { throw Config.stale }
                guard try lease.pending() == nil else { throw OmniWritePolicy.pending }
                try taskLinks.checkRevision()
                try file.replaceLocked(data, replacing: baseline)
            }
            install(updated, baseline: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Config.log.error("Missing copy commit rejected")
            throw error as? Problem ?? Config.failed
        }
    }

    func clearRemote() throws {
        guard issue == nil else { throw Config.unavailable }
        let next = items.filter { $0.origin != .omniFocus }
        let sanitized = weeks.map { $0.removingRemote() }
        var retained = preferences
        retained.savedCustomers = nil
        try publish(.init(items: next, preferences: retained, weeks: sanitized, catalog: nil), operation: .clearRemote)
        syncActivity.clear()
    }

    func setProjectDocument(_ key: EntryKey, projectID: String, linked: Bool, version: UUID) throws {
        guard TaskLinkPolicy.validID(projectID), let catalog,
              catalog.projects.contains(where: { $0.id == projectID }) ||
              (!linked && projectDocuments[projectID] != nil) else { throw Config.unknownProject }
        try checkRevision(version)
        var keys = projectDocuments[projectID] ?? []
        guard keys.contains(key) != linked else { return }
        if linked { keys.append(key) }
        else { keys.removeAll { $0 == key } }
        var updated = projectDocuments
        updated[projectID] = keys.isEmpty ? nil : keys
        try publish(snapshot(documents: updated), operation: .projectDocument)
    }

    func mergeSnapshot(_ snapshot: OmniSnapshot, links: [TaskLink], at: Date = Date(),
                       source: OmniSyncActivity.Source = .manual) throws {
        try snapshot.catalog.validate(records: snapshot.items)
        try merge(snapshot.items, links: links, at: at, catalog: snapshot.catalog, source: source)
    }

    func merge(_ records: [OmniPlanRecord], links: [TaskLink], at: Date = Date()) throws {
        guard catalog == nil else { throw Config.invalidSync }
        try merge(records, links: links, at: at, catalog: nil, source: .manual)
    }

    /// Only move a timeline to an unambiguous, newly observed completed copy.
    /// For a child, follow the copied tree back to its repeating ancestor. A
    /// similar title, a date change alone or reappearing history is insufficient.
    private func completedOccurrences(in records: [String: OmniPlanRecord], incoming: OmniCatalog?,
                                      known: Set<String>) -> [String: String] {
        guard let catalog, let prior = catalog.completionStates, let dates = catalog.plannedDates,
              let incoming, let current = incoming.completionStates else { return [:] }
        func matches(source: String, copy: String) -> Bool {
            var active = source, history = copy
            // Both catalogs have already passed the depth and cycle checks.
            while let previous = prior[active], !previous.past, current[active]?.past == false,
                  current[history]?.past == true, !known.contains(history),
                  records[active]?.status == .open, let row = records[history],
                  row.status == .completed, row.completed != nil, dates[active] == row.planned,
                  catalog.parents[active] == incoming.parents[active] {
                let originalParent = catalog.parents[active], copyParent = incoming.parents[history]
                if originalParent == copyParent { return previous.repeating }
                guard let originalParent, let copyParent,
                      TaskLinkPolicy.isOccurrence(copyParent, of: originalParent) else { return false }
                active = originalParent
                history = copyParent
            }
            return false
        }
        var copies = [String: String](), ambiguous = Set<String>()
        for (copy, state) in current where state.past && !known.contains(copy) {
            guard let source = TaskLinkPolicy.occurrenceSource(copy),
                  matches(source: source, copy: copy) else { continue }
            if copies.updateValue(copy, forKey: source) != nil { ambiguous.insert(source) }
        }
        if !ambiguous.isEmpty {
            // A child cannot prove which parent occurrence it belonged to
            // if two different copied trees match that same parent.
            for source in copies.keys {
                var ancestor: String? = source
                while let active = ancestor {
                    if ambiguous.contains(active) {
                        copies.removeValue(forKey: source)
                        break
                    }
                    ancestor = catalog.parents[active]
                }
            }
        }
        return copies
    }

    /// Only a complete, validated response may mark absent IDs as missing.
    /// Retain local scheduling overrides until the upstream planned day changes.
    private func merge(_ records: [OmniPlanRecord], links: [TaskLink], at: Date, catalog: OmniCatalog?,
                       source: OmniSyncActivity.Source) throws {
        guard issue == nil else { throw Config.unavailable }
        try PlanPolicy.validateDate(at)
        guard records.count <= PlanPolicy.maxRemote, links.count <= TaskLinkArchivePolicy.maxItems,
              lastSync.map({ at >= $0 }) ?? true else { throw Config.invalidSync }
        var byID = [String: OmniPlanRecord]()
        for (index, record) in records.enumerated() {
            do { try record.validate() }
            catch { throw Config.badRecord(index + Config.firstPosition, error: error) }
            guard record.status != .missing, byID.updateValue(record, forKey: record.id) == nil else {
                throw Config.invalidSync
            }
        }
        var associations = [String: TaskLink]()
        for link in links {
            guard let id = link.remoteID else { continue }
            guard TaskLinkPolicy.validID(id), link.anchor.map({ $0.key == link.key }) ?? true,
                  associations.updateValue(link, forKey: id) == nil else { throw Config.invalidSync }
            try link.anchor?.validate()
        }
        let known = Set(items.compactMap(\.remoteID))
        let completed = completedOccurrences(in: byID, incoming: catalog, known: known)
        // New history without one verifiable match must not let an existing
        // review edit the next active task. Re-reading known copies is inert.
        let arrivals = Set(byID.keys.lazy.filter { !known.contains($0) }.compactMap(TaskLinkPolicy.occurrenceSource))
        var uncertain = 0
        var timelines = [String: PlanItem]()
        var next = items
        for index in next.indices where next[index].origin == .omniFocus {
            guard let id = next[index].remoteID else { throw Config.invalidSync }
            let record = byID.removeValue(forKey: id)
            if let copy = completed[id] {
                timelines[copy] = next[index]
                // Keep the local identity and notes on the recurring source.
                // The next date begins a fresh timeline, even if unchanged.
                next[index].reviewID = UUID()
                next[index].remotePlan = nil
                next[index].planned = nil
                next[index].original = nil
                next[index].moves = []
            } else if catalog != nil, arrivals.contains(id) {
                next[index].reviewID = UUID()
                uncertain += 1
            }
            try update(&next[index], record: record, link: associations[id], at: at)
        }
        guard next.count + byID.count <= PlanPolicy.maxItems else { throw Config.full }
        for record in records where byID[record.id] != nil {
            var item = PlanItem(title: record.title, origin: .omniFocus)
            item.remoteID = record.id
            try update(&item, record: record, link: associations[record.id], at: at)
            if let timeline = timelines[record.id] {
                item.reviewID = timeline.reviewIdentity
                item.planned = timeline.planned
                item.original = timeline.original
                item.moves = timeline.moves
                item.extra = timeline.extra
            }
            next.append(item)
        }
        if catalog != nil {
            let series = WeekIdentities.series(in: next)
            WeekIdentities.mark(&next, sources: series)
        }
        let priorItems = items, priorCatalog = self.catalog, firstRead = lastSync == nil
        try publish(.init(items: next, preferences: preferences, lastSync: at, weeks: weeks,
                          catalog: catalog, projectDocuments: projectDocuments), operation: .merge)
        syncActivity.record(before: priorItems, beforeCatalog: priorCatalog, after: next, afterCatalog: catalog,
                            firstRead: firstRead, at: at, source: source)
        if uncertain > .zero {
            Config.log.warning("Detached uncertain recurring reviews, count \(uncertain, privacy: .public)")
        }
        if !timelines.isEmpty {
            Config.log.info("Preserved schedules for \(timelines.count, privacy: .public) completed occurrences")
        }
    }

    private func update(_ item: inout PlanItem, record: OmniPlanRecord?, link: TaskLink?, at: Date) throws {
        ExistingTaskLink.apply(link, to: &item)
        item.missing = record == nil
        guard let record else { return }
        item.title = record.title
        item.project = record.project
        item.tags = record.tags
        item.due = record.due
        item.completed = record.completed
        switch record.status {
        case .open: item.status = .todo
        case .completed: item.status = .done
        case .dropped: item.status = .cancelled
        case .missing: throw Config.invalidSync
        }
        let remote = record.planned.map(PlanPolicy.calendar.startOfDay)
        if item.remotePlan != remote {
            let previous = item.planned
            item.remotePlan = remote
            item.planned = remote
            try schedule(&item, previous: previous, reason: Config.remoteMove, at: at, source: .sync)
        }
    }

    private enum ScheduleSource { case manual, sync }

    private func schedule(_ item: inout PlanItem, previous: Date?, reason: String, at: Date,
                          source: ScheduleSource = .manual) throws {
        let calendar = PlanPolicy.calendar
        let to = item.planned.map(calendar.startOfDay)
        if previous.map(calendar.startOfDay) == to {
            item.planned = previous
            return
        }
        item.planned = to
        guard item.original != nil else {
            item.original = to
            return
        }
        if item.moves.count >= PlanPolicy.maxMoves {
            guard source == .sync, item.origin == .omniFocus else { throw Config.historyFull }
            guard item.moves.count < PlanPolicy.moveLimit(for: item.origin) else { throw Config.full }
            if item.moves.count == PlanPolicy.maxMoves {
                Config.log.info("Extending synchronized move history beyond the manual limit")
            }
        }
        guard previous == nil || !reason.isEmpty else { throw Config.reason }
        let description = reason.isEmpty ? Config.rescheduled : reason
        item.moves.append(PlanMove(from: previous, to: to, reason: description, at: at))
    }

    private func install(_ snapshot: Archive, baseline: Data?) {
        generation = UUID()
        self.baseline = baseline
        if weeks != (snapshot.weeks ?? []) { weeks = snapshot.weeks ?? [] }
        if preferences != snapshot.preferences { preferences = snapshot.preferences }
        if lastSync != snapshot.lastSync { lastSync = snapshot.lastSync }
        if catalog != snapshot.catalog { catalog = snapshot.catalog }
        if projectDocuments != (snapshot.projectDocuments ?? [:]) { projectDocuments = snapshot.projectDocuments ?? [:] }
        if items != snapshot.items { items = snapshot.items }
    }

    private func encoded(_ snapshot: Archive) throws -> Data {
        try snapshot.validate()
        // Do not duplicate selected text in plans.json. Old archives with
        // cached links are read normally and normalized on the next save.
        var persisted = snapshot
        ExistingTaskLink.project([], onto: &persisted.items)
        let data = try JSONEncoder().encode(persisted)
        guard data.count <= Config.maxBytes else { throw Config.full }
        return data
    }

    private func publish(_ snapshot: Archive, operation: Operation) throws {
        let trace = UUID().uuidString
        Config.log.info("Plan \(operation.rawValue, privacy: .public) started \(trace, privacy: .public)")
        do {
            let data = try encoded(snapshot)
            try File(home: home).publish(data, replacing: baseline)
            install(snapshot, baseline: data)
            Config.log.info("Plan commit \(trace, privacy: .public) finished, count \(snapshot.items.count, privacy: .public)")
        } catch {
            Config.log.error("Plan commit failed \(trace, privacy: .public)")
            throw error as? Problem ?? Config.failed
        }
    }
}
