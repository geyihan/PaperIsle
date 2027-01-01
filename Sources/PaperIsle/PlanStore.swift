import Combine
import Foundation
import IsleCore
import OSLog

enum PlanArchivePolicy: LocalArchivePolicy {
    static let file = Policy.PlanSource.file
    static let legacy = 1, weekly = 2, schema = 3, reviewSchema = 4
    static let outlineSchema = 5, syncedOutlineSchema = 6
    static let scheduledSchema = 7, syncedScheduledSchema = 8
    static let materialSchema = 9, syncedMaterialSchema = 10
    static let sessionSchema = 11, syncedSessionSchema = 12
    static let pinSchema = 13, syncedPinSchema = 14
    static let progressSchema = 15, syncedProgressSchema = 16
    static let goalSchema = 17, syncedGoalSchema = 18
    static let headingSchema = 19, syncedHeadingSchema = 20
    static let repeatSchema = 21, syncedRepeatSchema = 22
    static let partZone = Problem("原计划日与当前时区的日首不一致。请为首段另选日期，或切回原时区再调整。")
    static let editParts = Problem("此任务有分段排期，请在任务详情的“分段排期”中调整。")
    static let inheritedPartDeadline = Problem("下级任务的排期时段晚于新的上级截止时间，请先调整分段排期。")
    static let editLog = Problem("此任务已记录实际用时，请在用时明细中更正。")
    static let maxProjectDocuments = PlanPolicy.maxItems
    static let maxBytes = Policy.PlanSource.maxBytes
    static let log = Logger(subsystem: Policy.subsystem, category: "plans")
    static let unavailable = Problem("本机计划记录无法读取。原文件已保留，请检查后重新载入。")
    static let stale = Problem("计划记录已变化，请重新载入后再操作。")
    static let failed = Problem("计划未保存，请检查本机目录权限和磁盘空间。")
    static let full = Problem("本机计划已达容量上限，请先清理不需要的计划或 OmniFocus 缓存。")
    static let duplicateSource = Problem("这条 Markdown 待办已经加入计划。")
    static let invalidSync = Problem("OmniFocus 数据或任务关联不完整，已保留上次结果。")
    static let planFieldLost = Problem("当前 OmniFocus 无法读取原有计划日期，已保留上次同步和本机排期。请核对数据库和版本。")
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

enum PlanRepeatUpgradeBackup: LocalArchivePolicy {
    static let file = "plans-before-local-repeat.json"
    static let maxBytes = PlanArchivePolicy.maxBytes
    static let unavailable = Problem("无法保留启用本机重复任务前的备份，原计划未改写。")
    static let stale = unavailable
}

enum PlanHeadingUpgradeBackup: LocalArchivePolicy {
    static let file = "plans-before-project-headings.json"
    static let maxBytes = PlanArchivePolicy.maxBytes
    static let unavailable = Problem("无法保留添加项目分节前的备份，原计划未改写。")
    static let stale = unavailable
}

enum PlanGoalUpgradeBackup: LocalArchivePolicy {
    static let file = "plans-before-1.0.0.json"
    static let maxBytes = PlanArchivePolicy.maxBytes
    static let unavailable = Problem("无法保留设置每周目标或核对时段前的备份，原计划未改写。")
    static let stale = unavailable
}

enum PlanProgressUpgradeBackup: LocalArchivePolicy {
    static let file = "plans-before-0.99.0.json"
    static let maxBytes = PlanArchivePolicy.maxBytes
    static let unavailable = Problem("无法保留记录进展前的备份，原计划未改写。")
    static let stale = unavailable
}

enum PlanPinUpgradeBackup: LocalArchivePolicy {
    static let file = "plans-before-0.93.0.json"
    static let maxBytes = PlanArchivePolicy.maxBytes
    static let unavailable = Problem("无法保留固定排期升级前的备份，原计划未改写。")
    static let stale = unavailable
}

enum PlanSessionUpgradeBackup: LocalArchivePolicy {
    static let file = "plans-before-0.92.0.json"
    static let maxBytes = PlanArchivePolicy.maxBytes
    static let unavailable = Problem("无法保留分段排期和用时记录升级前的备份，原计划未改写。")
    static let stale = unavailable
}

enum PlanUpgradeBackup: LocalArchivePolicy {
    static let file = "plans-before-0.62.0.json"
    static let maxBytes = PlanArchivePolicy.maxBytes
    static let unavailable = Problem("无法保留升级前的计划备份，未改写计划。请检查备份文件、权限和可用空间。")
    static let stale = unavailable
}

/// Count growth against both archives. A pending submission can already
/// exist on the host. A newer full import supersedes an earlier receipt.
struct PlanCreationCapacity: Sendable {
    let local: Int
    let reserved: Int
    let remote: Int?
    private let available: Bool

    @MainActor init(plans: PlanStore) {
        self.init(items: plans.items, catalog: plans.catalog, links: plans.taskLinks.items,
                  lastSync: plans.lastSync, available: plans.issue == nil && plans.taskLinks.issue == nil)
    }

    init(items: [PlanItem], catalog: OmniCatalog?, links: [TaskLink], lastSync: Date?,
         available: Bool = true) {
        self.available = available && items.count <= PlanPolicy.maxItems &&
            links.count <= TaskLinkArchivePolicy.maxItems && (catalog?.taskIDs.count ?? .zero) <= PlanPolicy.maxRemote
        guard self.available else {
            local = .zero
            reserved = .zero
            remote = catalog == nil ? nil : .zero
            return
        }
        var pending = Int.zero, receipts = Set<String>()
        for link in links {
            guard let id = link.remoteID else { pending += OmniWritePolicy.one; continue }
            guard link.status != .missing else { continue }
            if let lastSync, let observed = link.observedAt, observed < lastSync { continue }
            receipts.insert(id)
        }
        // A missing plan item can reappear remotely without taking a second
        // local slot. The remote catalog may still need space for that ID.
        var newItems = receipts
        if !newItems.isEmpty { newItems.subtract(items.lazy.compactMap(\.remoteID)) }
        reserved = pending + newItems.count
        local = max(.zero, PlanPolicy.maxItems - items.count - reserved)
        remote = catalog.map { catalog in
            let extra = receipts.isEmpty ? Int.zero : receipts.subtracting(catalog.taskIDs).count
            return max(.zero, PlanPolicy.maxRemote - catalog.taskIDs.count - pending - extra)
        }
    }

    func allows(remote requiresRemote: Bool, additional: Int = OmniWritePolicy.one) -> Bool {
        available && additional > .zero && additional <= local &&
            (!requiresRemote || additional <= (remote ?? .zero))
    }
}

extension GanttDateBounds.Index {
    /// Build once per batch, with parents from the full archive rather than the visible rows.
    init(timeBlocks items: [PlanItem], catalog: OmniCatalog?) throws {
        guard items.count <= PlanPolicy.maxItems else { throw PlanArchivePolicy.full }
        var records = [UUID:PlanItem](minimumCapacity: items.count)
        for record in items {
            guard records.updateValue(record, forKey: record.id) == nil else { throw PlanPolicy.invalid }
        }
        self.init(items: records, catalog: catalog)
    }

    func validateMove(_ item: PlanItem, to day: Date, zone: TimeZone = .current) throws {
        let inherited = item.remoteID.flatMap { catalog?.plannedDates?[$0] }
        try resolve(item).validateBatchDay(item, on: day, inherited: inherited, zone: zone)
    }

    func conflicts(_ item: PlanItem, on day: Date, zone: TimeZone = .current) -> Bool {
        (try? validateMove(item, to: day, zone: zone)) == nil
    }

    /// Moving an ancestor can tighten the deadline of an unchanged leaf. Compare
    /// final bounds once per open split task, preserving unrelated legacy conflicts.
    fileprivate func checkTightenedPartDeadlines(previous: [PlanItem]) throws {
        guard items.values.contains(where: { $0.scheduleParts != nil && $0.localParentID != nil }) else { return }
        let before = try Self(timeBlocks: previous, catalog: nil)
        for item in items.values where item.origin == .local && item.isUnfinished &&
            item.localParentID != nil && item.scheduleParts != nil {
            try Task.checkCancellation()
            guard let parts = item.scheduleParts, let prior = before.items[item.id],
                  let limit = try resolve(item).localPartDeadline() else { continue }
            if let old = try before.resolve(prior).localPartDeadline(), old <= limit { continue }
            for part in parts {
                guard try part.interval().end <= limit else {
                    PlanArchivePolicy.log.notice("Rejected inherited deadline before a reserved segment ends")
                    throw PlanArchivePolicy.inheritedPartDeadline
                }
            }
        }
    }
}

extension PlanItem {
    fileprivate func changesLocalBounds(_ next: PlanItem) -> Bool {
        origin == .local && (due != next.due || localParentID != next.localParentID)
    }

    fileprivate func checkWholeTaskEdit(_ next: PlanItem) throws {
        guard next.progressLog == progressLog else { throw PlanProgressPolicy.immutable }
        guard scheduleParts == next.scheduleParts, scheduleParts == nil ||
              (planned == next.planned && plannedClock == next.plannedClock) else {
            throw PlanArchivePolicy.editParts
        }
        if workLog != nil, workLog == next.workLog, actualMinutes != next.actualMinutes {
            throw PlanArchivePolicy.editLog
        }
    }
}

extension GanttDateBounds {
    fileprivate func localPartDeadline() throws -> Date? {
        guard let due = inheritedDue else { return nil }
        let calendar = PlanPolicy.calendar
        guard due == calendar.startOfDay(for: due) else { return due }
        guard let day = calendar.dateInterval(of: .day, for: due) else { throw PlanPolicy.invalid }
        return day.end
    }

    func validateParts(for item: PlanItem) throws {
        guard let parts = item.scheduleParts else { return }
        try item.validateScheduleParts()
        let deadline = try localPartDeadline()
        for part in parts {
            try validateTimeBlock(for: item, day: part.day, clock: part.clock)
            if let deadline, try part.interval().end > deadline { throw PlanDeadline.exceeded }
        }
    }

    /// Drop previews and the final save must use the same task and inherited limits.
    static func timeBlock(for item: PlanItem, items: [PlanItem], catalog: OmniCatalog?) throws -> Self {
        let index = try Index(timeBlocks: items, catalog: item.origin == .omniFocus ? catalog : nil)
        guard index.items[item.id] == item else { throw PlanArchivePolicy.stale }
        return try index.resolve(item)
    }

    func validateTimeBlock(for item: PlanItem, day: Date, clock: PlanClock?, zone: TimeZone = .current) throws {
        try PlanPolicy.validateDate(day)
        try PlanPolicy.validateDate(item.due)
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        let target = calendar.startOfDay(for: day)
        try PlanPolicy.validateDate(target)
        // Only a remote deadline at midnight represents an exact instant.
        // Local date-only deadlines include that day. A DST gap or fold is never a valid slot.
        let exact = item.origin == .omniFocus ? clock?.exactDate(on: target, in: zone) : nil
        try validate(day: target, clock: clock, due: item.due, zone: zone, exact: exact)
    }
}

/// The planner owns its local timeline. Document links have a separate,
/// authoritative archive and are joined to the live plan by exact task ID.
@MainActor
final class PlanStore: ObservableObject {
    private typealias Config = PlanArchivePolicy
    private typealias File = LocalArchiveFile<Config>
    private enum Operation: String {
        case save, remove, configure, merge, clearRemote, saveWeek, deleteWeek, reschedule, projectDocument, dependencies, material, directory
        case calendarMove, projectHeading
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

    private struct Archive: Codable, Sendable {
        let schema: Int
        var items: [PlanItem]
        let preferences: PlanPreferences
        let lastSync: Date?
        let weeks: [WeekSnapshot]?
        let catalog: OmniCatalog?
        let projectDocuments: [String: [EntryKey]]?
        let dependencies: [PlanDependency]?
        let directories: [String: [CustomerDirectory]]?

        init(items: [PlanItem] = [], preferences: PlanPreferences = .init(), lastSync: Date? = nil,
             weeks: [WeekSnapshot], catalog: OmniCatalog?, projectDocuments: [String: [EntryKey]] = [:],
             dependencies: [PlanDependency] = [], directories: [String: [CustomerDirectory]] = [:]) {
            let hasScheduled = !dependencies.isEmpty ||
                preferences.hasScheduledSettings ||
                weeks.contains { $0.entries.contains { $0.durationDays != nil } } ||
                items.contains(where: \.hasScheduledFields) ||
                (catalog?.hasExtendedMetadata == true)
            // Old clients must reject archives with a catalog or scheduled metadata.
            self.directories = directories.isEmpty ? nil : directories
            if items.contains(where: { $0.localRepeat != nil }) {
                schema = catalog == nil ? Config.repeatSchema : Config.syncedRepeatSchema
            } else if preferences.projectHeadings != nil {
                schema = catalog == nil ? Config.headingSchema : Config.syncedHeadingSchema
            } else if preferences.weeklyProjectGoals != nil ||
                items.contains(where: { $0.progressLog?.containsPartReview == true }) {
                schema = catalog == nil ? Config.goalSchema : Config.syncedGoalSchema
            } else if items.contains(where: { $0.progressLog != nil }) {
                schema = catalog == nil ? Config.progressSchema : Config.syncedProgressSchema
            } else if items.contains(where: \.hasSchedulePin) {
                schema = catalog == nil ? Config.pinSchema : Config.syncedPinSchema
            } else if preferences.capacitySettings?.availabilityWindows != nil || items.contains(where: \.hasSessionFields) {
                schema = catalog == nil ? Config.sessionSchema : Config.syncedSessionSchema
            } else if !directories.isEmpty || items.contains(where: { $0.materials != nil }) {
                schema = catalog == nil ? Config.materialSchema : Config.syncedMaterialSchema
            } else if hasScheduled {
                schema = catalog == nil ? Config.scheduledSchema : Config.syncedScheduledSchema
            } else if items.contains(where: { $0.localParentID != nil }) {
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
            self.dependencies = schema >= Config.scheduledSchema
                ? (dependencies.isEmpty ? nil : dependencies) : nil
            self.items = items
            self.preferences = preferences
            self.lastSync = lastSync
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let schema = try fields.decode(Int.self, forKey: .schema)
            let catalog: OmniCatalog?
            let documents: [String: [EntryKey]]
            if schema == Config.schema || schema == Config.reviewSchema ||
                schema == Config.syncedOutlineSchema || schema == Config.syncedScheduledSchema ||
                schema == Config.syncedMaterialSchema || schema == Config.syncedSessionSchema ||
                schema == Config.syncedPinSchema || schema == Config.syncedProgressSchema ||
                schema == Config.syncedGoalSchema || schema == Config.syncedHeadingSchema ||
                schema == Config.syncedRepeatSchema {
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
            case Config.weekly, Config.schema, Config.reviewSchema,
                 Config.outlineSchema, Config.syncedOutlineSchema,
                 Config.scheduledSchema, Config.syncedScheduledSchema, Config.materialSchema, Config.syncedMaterialSchema,
                 Config.sessionSchema, Config.syncedSessionSchema, Config.pinSchema, Config.syncedPinSchema,
                 Config.progressSchema, Config.syncedProgressSchema, Config.goalSchema, Config.syncedGoalSchema,
                 Config.headingSchema, Config.syncedHeadingSchema, Config.repeatSchema, Config.syncedRepeatSchema:
                var records = try fields.nestedUnkeyedContainer(forKey: .weeks)
                guard catalog != nil || schema == Config.outlineSchema ||
                      schema == Config.scheduledSchema || schema == Config.materialSchema ||
                      schema == Config.sessionSchema || schema == Config.pinSchema ||
                      schema == Config.progressSchema || schema == Config.goalSchema ||
                      schema == Config.headingSchema || schema == Config.repeatSchema || !records.isAtEnd,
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
            var dependencies = [PlanDependency]()
            var directories = [String: [CustomerDirectory]]()
            if fields.contains(.directories) {
                guard schema == Config.syncedMaterialSchema || schema == Config.syncedSessionSchema ||
                      schema == Config.syncedPinSchema || schema == Config.syncedProgressSchema ||
                      schema == Config.syncedGoalSchema || schema == Config.syncedHeadingSchema ||
                      schema == Config.syncedRepeatSchema else { throw Config.unavailable }
                directories = try fields.decode([String: [CustomerDirectory]].self, forKey: .directories)
                guard !directories.isEmpty else { throw Config.unavailable }
                try CustomerDirectory.validate(directories)
            }
            if schema >= Config.scheduledSchema {
                if fields.contains(.dependencies), try !fields.decodeNil(forKey: .dependencies) {
                    var edges = try fields.nestedUnkeyedContainer(forKey: .dependencies)
                    guard (edges.count ?? .zero) <= PlanDependencyValidator.maxDependencies else {
                        throw PlanDependencyValidator.full
                    }
                    while !edges.isAtEnd {
                        guard dependencies.count < PlanDependencyValidator.maxDependencies else {
                            throw PlanDependencyValidator.full
                        }
                        dependencies.append(try edges.decode(PlanDependency.self))
                    }
                }
            } else {
                guard !fields.contains(.dependencies) else { throw Config.unavailable }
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
                      catalog: catalog, projectDocuments: documents, dependencies: dependencies, directories: directories)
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
            if let directories {
                guard catalog != nil else { throw Config.invalidSync }
                try CustomerDirectory.validate(directories)
            }
            guard items.reduce(0, { $0 + ($1.materials?.count ?? .zero) }) <= MaterialPolicy.total else { throw MaterialPolicy.limit }
            var ids = Set<UUID>(), remote = Set<String>(), sources = Set<MarkdownSource>()
            var progress = Set<UUID>()
            for item in items {
                try item.validate()
                for record in item.progressLog?.entries ?? [] {
                    guard progress.count < PlanProgressPolicy.totalLimit else { throw PlanProgressPolicy.full }
                    guard progress.insert(record.id).inserted else { throw PlanProgressPolicy.invalid }
                }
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
            try PlanWorkLog.validate(items)
            if schema >= Config.repeatSchema { try LocalRepeatPolicy.validateSeries(items) }
            try LocalTaskTree.check(items)
            try WeekIdentities.validate(items)
            if let headings = preferences.projectHeadings {
                // Reject dangling or cross-project assignments on disk. Only a verified
                // task change is allowed to prune membership, never decoding or filtering.
                guard try headings.retainingTasks(items, catalog: catalog) == headings else { throw Config.unavailable }
            }
            try PlanDependencyValidator.validate(dependencies ?? [], items: items)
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
    var reportHome: URL { home }
    private var baseline: Data? {
        didSet { cachedReportDigest = nil }
    }
    private var cachedReportDigest: Data?
    var reportDigest: Data {
        if let cachedReportDigest { return cachedReportDigest }
        let value = ReportSourceStamp.digest(baseline)
        cachedReportDigest = value
        return value
    }
    private var installedSchema = Config.legacy
    let taskLinks: TaskLinkStore
    let syncActivity = OmniSyncActivity()
    private let writes: PlanWriteQueue
    private(set) var derivedCache = PlanDerivedCache()
    @Published private(set) var generation = UUID() {
        didSet { derivedCache = PlanDerivedCache() }
    }
    @Published private(set) var smartBatchUndo: SmartBatchUndo?
    @Published private(set) var items = [PlanItem]()
    @Published private(set) var weeks = [WeekSnapshot]()
    @Published private(set) var preferences = PlanPreferences()
    @Published private(set) var lastSync: Date?
    @Published private(set) var catalog: OmniCatalog?
    private(set) var headingDirectory = ProjectHeadingDirectory(catalog: nil)
    @Published private(set) var projectDocuments = [String: [EntryKey]]()
    @Published private(set) var dependencies = [PlanDependency]()
    @Published private(set) var directories = [String: [CustomerDirectory]]()
    private(set) var materialIndex = TaskMaterialIndex(items: [])
    @Published private(set) var issue: String?

    private let weekRecorder: WeekBaselineRecorder?

    init(home: URL = Desktop.home, writes: PlanWriteQueue? = nil, weekClock: (@MainActor () -> Date)? = nil,
         weekCatalog: @escaping @MainActor () -> Bool = { true }) {
        self.home = home
        self.writes = writes ?? PlanWriteQueue()
        weekRecorder = weekClock.map { WeekBaselineRecorder(clock: $0, useCatalog: weekCatalog) }
        taskLinks = TaskLinkStore(home: home)
        reload()
    }

    func captureWeekIfNeeded() {
        weekRecorder?.capture(self)
    }

    func weekConfirmationTime(omniEnabled: Bool) throws -> Date {
        guard let weekRecorder else { throw WeekBaselinePolicy.confirmationStale }
        return try weekRecorder.now(omniEnabled: omniEnabled)
    }

    private func readArchive() throws -> (Archive, Data?) {
        let bytes = try File(home: home).read()
        return (try decodeArchive(bytes), bytes)
    }

    private func decodeArchive(_ bytes: Data?) throws -> Archive {
        try bytes.map { try JSONDecoder().decode(Archive.self, from: $0) } ?? Archive(weeks: [], catalog: nil)
    }

    func reload() {
        taskLinks.reload()
        defer { captureWeekIfNeeded() }
        do {
            let bytes = try File(home: home).read()
            // Reopening a view with the exact same file must not invalidate a
            // running read. Recovery from an earlier read error still installs.
            if issue == nil, baseline == bytes {
                reconcileTaskLinks()
                return
            }
            // The installed snapshot already validated identical bytes. A failed
            // read always retries decoding, even when the file is now absent.
            var snapshot = try decodeArchive(bytes)
            weekRecorder?.invalidate()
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
        materialIndex = TaskMaterialIndex(items: current)
        items = current
    }

    /// Preserve the last successful import across unrelated local edits.
    private typealias BuildArchive = @Sendable () throws -> Archive
    private typealias TaskChange = (build: BuildArchive, checkLinks: (@Sendable () throws -> Void)?)
    private typealias Occurrence = (current: PlanItem, next: PlanItem)

    private func snapshotBuilder(items: [PlanItem]? = nil, preferences: PlanPreferences? = nil,
                                 weeks: [WeekSnapshot]? = nil, documents: [String: [EntryKey]]? = nil,
                                 dependencies: [PlanDependency]? = nil,
                                 directories: [String: [CustomerDirectory]]? = nil,
                                 occurrences: [Occurrence] = []) -> BuildArchive {
        // Capture the revision as values. Neither the builder nor the encoder
        // reads a live store when running on a background executor.
        let previous = self.items, next = items ?? previous, prefs = preferences ?? self.preferences
        let history = weeks ?? self.weeks, docs = documents ?? projectDocuments
        let links = dependencies ?? self.dependencies, folders = directories ?? self.directories
        let changed = items != nil
        return { [catalog, lastSync] in
            var retained = prefs.retainingFocus(in: next)
            if changed {
                if !occurrences.isEmpty {
                    retained.projectHeadings = try retained.projectHeadings?.assigningNextOccurrences(occurrences)
                }
                retained.projectHeadings = try retained.projectHeadings?.retainingTasks(next, catalog: catalog, previous: previous)
                if let goals = retained.weeklyProjectGoals {
                    retained.weeklyProjectGoals = ProjectWeeklyGoals.retaining(goals, from: previous, in: next, catalog: catalog)
                }
            }
            return Archive(items: next, preferences: retained, lastSync: lastSync, weeks: history,
                           catalog: catalog, projectDocuments: docs, dependencies: links, directories: folders)
        }
    }

    private func snapshot(items: [PlanItem]? = nil, preferences: PlanPreferences? = nil,
                          weeks: [WeekSnapshot]? = nil, documents: [String: [EntryKey]]? = nil,
                          dependencies: [PlanDependency]? = nil, directories: [String: [CustomerDirectory]]? = nil) throws -> Archive {
        try snapshotBuilder(items: items, preferences: preferences, weeks: weeks, documents: documents,
                            dependencies: dependencies, directories: directories)()
    }

    func configure(_ preferences: PlanPreferences) throws {
        guard issue == nil else { throw Config.unavailable }
        guard self.preferences.projectHeadings == preferences.projectHeadings else { throw Config.stale }
        try preferences.validate()
        try publish(snapshot(preferences: preferences), operation: .configure)
    }

    /// Both the menu and the editor carry the task and plan revision from
    /// which they were opened. A selection cannot authorize a different task.
    func editHeading(_ edit: ProjectHeadings.Edit, for item: PlanItem, version: UUID,
                     omniEnabled: Bool) throws {
        let id = try validateHeading(edit, item: item, version: version, omniEnabled: omniEnabled)
        try applyHeading(edit, projectID: id)
    }

    private func validateHeading(_ edit: ProjectHeadings.Edit, item: PlanItem, version: UUID,
                                 omniEnabled: Bool) throws -> String {
        try checkRevision(version)
        guard let project = item.project, headingDirectory.permits(item, omniEnabled: omniEnabled),
              items.contains(item),
              try preferences.workScope.resolve(catalog: omniEnabled ? catalog : nil).includes(item)
        else { throw Config.stale }
        switch edit {
        case .assign(let member, _), .create(_, .some(let member)):
            guard member == item.reviewIdentity else { throw Config.stale }
        case .create(_, nil), .rename, .move, .delete: break
        }
        return project.id
    }

    /// A project without tasks may have headings. Verify its live directory
    /// entry and scope independently, without fabricating a task for access.
    func headingProject(_ id: String, version: UUID, omniEnabled: Bool) throws -> PlanFacet {
        try checkRevision(version)
        guard TaskLinkPolicy.validID(id), headingDirectory.permitsProject(id, omniEnabled: omniEnabled),
              let catalog, try preferences.workScope.resolve(catalog: catalog).allowsProject(id),
              let project = try catalog.projectFacets().first(where: { $0.id == id })
        else { throw Config.stale }
        return project
    }

    func editHeading(_ edit: ProjectHeadings.Edit, in projectID: String, version: UUID, omniEnabled: Bool) throws {
        try validateHeading(edit, projectID: projectID, version: version, omniEnabled: omniEnabled)
        try applyHeading(edit, projectID: projectID)
    }

    private func validateHeading(_ edit: ProjectHeadings.Edit, projectID: String, version: UUID,
                                 omniEnabled: Bool) throws {
        switch edit {
        case .assign, .create(_, .some): throw Config.stale
        case .create(_, nil), .rename, .move, .delete: break
        }
        _ = try headingProject(projectID, version: version, omniEnabled: omniEnabled)
    }

    private func headingChange(_ edit: ProjectHeadings.Edit, projectID: String) throws -> BuildArchive? {
        var next = preferences
        let result = try (preferences.projectHeadings ?? .init()).applying(edit, in: projectID)
        next.projectHeadings = result.headings.isEmpty ? nil : result
        return next == preferences ? nil : snapshotBuilder(preferences: next)
    }

    private func applyHeading(_ edit: ProjectHeadings.Edit, projectID: String) throws {
        if let build = try headingChange(edit, projectID: projectID) {
            try publish(build(), operation: .projectHeading)
        }
    }

    func editHeadingFromUI(_ edit: ProjectHeadings.Edit, for item: PlanItem, version: UUID,
                           omniEnabled: Bool, verifyBeforeCommit: @MainActor () throws -> Void = {}) async throws {
        try await writes.run {
            let id = try validateHeading(edit, item: item, version: version, omniEnabled: omniEnabled)
            if let build = try headingChange(edit, projectID: id) {
                try await publishPrepared(build, operation: .projectHeading, verifyBeforeCommit: verifyBeforeCommit)
            }
        }
    }

    func editHeadingFromUI(_ edit: ProjectHeadings.Edit, in projectID: String, version: UUID,
                           omniEnabled: Bool, verifyBeforeCommit: @MainActor () throws -> Void = {}) async throws {
        try await writes.run {
            try validateHeading(edit, projectID: projectID, version: version, omniEnabled: omniEnabled)
            if let build = try headingChange(edit, projectID: projectID) {
                try await publishPrepared(build, operation: .projectHeading, verifyBeforeCommit: verifyBeforeCommit)
            }
        }
    }

    func saveDependencies(_ next: [PlanDependency], version: UUID,
                          checking lags: GanttLagArchive.Snapshot? = nil) throws {
        try checkRevision(version)
        try PlanDependencyValidator.validate(next, items: items)
        if !Set(next).isSubset(of: Set(dependencies)),
           GanttDependencyGraph(items: items, catalog: catalog, explicit: next).hasCycle {
            throw PlanDependencyValidator.cycle
        }
        try publish(snapshot(dependencies: next), operation: .dependencies, checking: lags)
    }

    func toggleWeeklyFocus(_ id: UUID, weekStart: Date) throws -> Bool {
        guard issue == nil else { throw Config.unavailable }
        try WeekPolicy.validate(weekStart)
        guard items.contains(where: { $0.id == id && !$0.missing && $0.status.countsAsWork }) else {
            throw Config.stale
        }
        let key = WeekPolicy.key(weekStart)
        var next = preferences
        var map = next.weeklyFocus ?? [:]
        var list = map[key] ?? []
        let added: Bool
        if let index = list.firstIndex(of: id) {
            list.remove(at: index)
            added = false
        } else {
            guard list.count < PlanCapacitySettings.maxWeeklyFocus else {
                throw Problem("每周最多置顶 \(PlanCapacitySettings.maxWeeklyFocus) 项本周重点。")
            }
            list.append(id)
            added = true
        }
        if list.isEmpty { map.removeValue(forKey: key) }
        else { map[key] = list }
        next.weeklyFocus = map.isEmpty ? nil : map
        try configure(next)
        return added
    }

    struct QuickMoveUndo: Equatable {
        fileprivate let before: PlanItem
        fileprivate let after: PlanItem
        let version: UUID
        var id: UUID { before.id }
        var title: String { before.title }
    }

    @discardableResult
    func quickMove(_ item: PlanItem, to target: Date?, reason: String, version: UUID) throws -> QuickMoveUndo {
        try checkRevision(version)
        guard item.scheduleParts == nil else { throw Config.editParts }
        if let target {
            let bounds = try GanttDateBounds.timeBlock(for: item, items: items, catalog: catalog)
            try bounds.validateTimeBlock(for: item, day: target, clock: item.plannedClock)
        }
        var updated = item
        updated.planned = target.map(PlanPolicy.calendar.startOfDay)
        if updated.planned == nil { updated.plannedClock = nil }
        try save(updated, replacing: item, reason: reason)
        guard let saved = items.first(where: { $0.id == item.id }) else { throw Config.stale }
        return QuickMoveUndo(before: item, after: saved, version: generation)
    }

    func undoQuickMove(_ token: QuickMoveUndo) throws {
        try checkRevision(token.version)
        guard let index = items.firstIndex(where: { $0.id == token.id }), items[index] == token.after else {
            throw Config.stale
        }
        var next = items
        next[index] = token.before
        try publish(snapshot(items: next), operation: .save)
    }

    @discardableResult
    func updateQuickMoveReason(_ token: QuickMoveUndo, reason: String) throws -> QuickMoveUndo {
        try checkRevision(token.version)
        let cleaned = reason.clean
        try WeekSchedule.checkReason(cleaned)
        guard !cleaned.isEmpty else { throw Config.reason }
        guard let index = items.firstIndex(where: { $0.id == token.id }),
              items[index] == token.after, !items[index].moves.isEmpty else {
            throw Config.stale
        }
        var next = items
        let last = next[index].moves[next[index].moves.count - 1]
        next[index].moves[next[index].moves.count - 1] = PlanMove(from: last.from, to: last.to,
                                                                  reason: cleaned, at: last.at)
        try publish(snapshot(items: next), operation: .save)
        return QuickMoveUndo(before: token.before, after: next[index], version: generation)
    }

    /// Update a task's scheduled day, wall-clock time, and/or local estimated duration
    /// in a single validated commit with undo support. Same-day clock edits never burn a move slot.
    @discardableResult
    func updateTimeBlock(
        _ item: PlanItem,
        day: Date,
        clock: PlanClock?,
        estimatedMinutes: Int?,
        reason: String,
        version: UUID,
        checking lags: GanttLagArchive.Snapshot? = nil
    ) throws -> QuickMoveUndo {
        try checkRevision(version)
        guard item.scheduleParts == nil else { throw Config.editParts }
        if let estimatedMinutes, !PlanCapacitySettings.estimatedRange.contains(estimatedMinutes) {
            throw PlanPolicy.invalid
        }
        let bounds = try GanttDateBounds.timeBlock(for: item, items: items, catalog: catalog)
        try bounds.validateTimeBlock(for: item, day: day, clock: clock)
        var updated = item
        updated.planned = PlanPolicy.calendar.startOfDay(for: day)
        updated.plannedClock = clock
        if let estimatedMinutes, item.origin != .omniFocus {
            updated.estimatedMinutes = estimatedMinutes
        }
        try save(updated, replacing: item, reason: reason) {
            if let lags {
                guard lags.version == generation else { throw GanttLagPolicy.stale }
                try GanttLagArchive(home: home).check(lags)
            }
        }
        guard let saved = items.first(where: { $0.id == item.id }) else { throw Config.stale }
        return QuickMoveUndo(before: item, after: saved, version: generation)
    }

    /// Atomically commit a batch of local planning updates (used by Morning Planning & Evening Wrap-up).
    func commitBatch(_ updates: [(before: PlanItem, after: PlanItem, reason: String)], version: UUID,
                     checking lags: GanttLagArchive.Snapshot? = nil) throws {
        guard !updates.isEmpty else { return }
        let update = try batchChange(updates, version: version)
        try publish(update.build(), operation: .save, checking: lags) { try update.checkLinks?() }
    }

    func completeFromBoard(_ originals: [PlanItem], version: UUID,
                           verifyBeforeCommit: @MainActor () throws -> Void) async throws {
        try await writes.run {
            guard !originals.isEmpty, originals.count <= items.count else { throw Config.stale }
            let now = Date.now
            let updates = try originals.map { item in
                guard item.origin == .local, item.isUnfinished else { throw Config.stale }
                return (item, try PlanWorkflow.updating(item, status: .done, now: now), "")
            }
            let update = try batchChange(updates, version: version)
            try await publishPrepared(update.build, operation: .save) {
                try verifyBeforeCommit()
                try update.checkLinks?()
            }
        }
    }

    private func batchChange(_ updates: [(before: PlanItem, after: PlanItem, reason: String)],
                             version: UUID) throws -> TaskChange {
        try checkRevision(version)
        guard updates.count <= items.count else { throw Config.stale }
        let now = Date()
        var next = items
        var indices = [UUID:Int]()
        for (index, item) in items.enumerated() {
            guard indices.updateValue(index, forKey: item.id) == nil else { throw Config.stale }
        }
        var cancelledIDs = Set<UUID>()
        var occurrences = [Occurrence]()
        for entry in updates {
            try WeekSchedule.checkReason(entry.reason)
            guard let index = indices.removeValue(forKey: entry.before.id),
                  entry.after.id == entry.before.id, next[index] == entry.before,
                  entry.before.origin == entry.after.origin,
                  entry.before.localRepeat == entry.after.localRepeat else { throw Config.stale }
            var updated = entry.after
            guard updated.workLog == entry.before.workLog else { throw Config.editLog }
            try entry.before.checkWholeTaskEdit(updated)
            if entry.before.origin == .omniFocus {
                var allowed = entry.before
                allowed.planned = updated.planned
                allowed.note = updated.note
                allowed.extra = updated.extra
                allowed.plannedClock = updated.plannedClock
                allowed.durationDays = updated.durationDays
                allowed.actualMinutes = updated.actualMinutes
                guard allowed == updated else { throw Config.remoteOnly }
            }
            try PlanPolicy.validateDate(updated.planned)
            try PlanPolicy.validateDate(updated.due)
            if updated.planned == nil { updated.plannedClock = nil }
            try schedule(&updated, previous: entry.before.planned, reason: entry.reason.clean, at: now)
            if let future = try LocalRepeatPolicy.successor(before: entry.before, after: updated) {
                occurrences.append((updated, future))
            }
            if !updated.status.countsAsWork { cancelledIDs.insert(updated.id) }
            next[index] = updated
        }
        // A parent deadline can itself change in the batch. Check the final
        // hierarchy before committing so the order of updates cannot bypass it.
        let limits = try GanttDateBounds.Index(timeBlocks: next, catalog: catalog)
        if updates.contains(where: { $0.before.changesLocalBounds($0.after) }) {
            try limits.checkTightenedPartDeadlines(previous: items)
        }
        for entry in updates {
            guard let task = limits.items[entry.after.id] else { throw Config.stale }
            if let day = task.planned, task.status.countsAsWork {
                try limits.validateMove(task, to: day)
            }
        }
        let nextDeps = cancelledIDs.isEmpty
            ? dependencies
            : PlanDependencyValidator.pruning(removedIDs: cancelledIDs, from: dependencies)
        return try taskSnapshot(next, dependencies: nextDeps, occurrences: occurrences)
    }

    // Keep completion and all newly generated tasks in one locked swap. A
    // receipt arriving during preparation must invalidate the capacity check.
    private func taskSnapshot(_ next: [PlanItem], dependencies: [PlanDependency],
                              occurrences: [Occurrence], checkLinks: (@Sendable () throws -> Void)? = nil) throws -> TaskChange {
        guard !occurrences.isEmpty else {
            return (snapshotBuilder(items: next, dependencies: dependencies), checkLinks)
        }
        let verify = try checkCreationCapacity(remote: false, additional: occurrences.count)
        Config.log.debug("Preparing local occurrences, count=\(occurrences.count, privacy: .public)")
        let combined = occurrences.map(\.next) + next
        return (snapshotBuilder(items: combined, dependencies: dependencies, occurrences: occurrences), {
            try checkLinks?()
            try verify()
        })
    }

    /// Capture the receipt revision used for the count. Reread those exact
    /// bytes under the archive lock or on the external writer's serial lane.
    func checkCreationCapacity(remote: Bool, additional: Int = OmniWritePolicy.one) throws
        -> @Sendable () throws -> Void {
        guard issue == nil else { throw Config.unavailable }
        try taskLinks.checkRevision()
        guard PlanCreationCapacity(plans: self).allows(remote: remote, additional: additional) else {
            Config.log.warning("Creation blocked by plan or remote capacity including outstanding receipts")
            throw Config.full
        }
        return taskLinks.reviewRevisionCheck()
    }

    func save(_ item: PlanItem, replacing original: PlanItem?, reason: String = "",
              verifyBeforeCommit: () throws -> Void = {}) throws {
        try validateTaskEdit(item, replacing: original)
        try persistTask(item, replacing: original, reason: reason, verifyBeforeCommit: verifyBeforeCommit)
    }

    private func validateTaskEdit(_ item: PlanItem, replacing original: PlanItem?) throws {
        if let original {
            try original.checkWholeTaskEdit(item)
            // Focus commits the note and a single new session atomically. No general
            // task edit may erase prior sessions or turn them back into a minute total.
            if original.workLog != item.workLog {
                guard let session = item.workLog?.sessions.last else { throw Config.editLog }
                var expected = original
                try expected.recordWork(session)
                guard expected.workLog == item.workLog else { throw Config.editLog }
            }
        }
    }

    /// Edits tied to an editor or a creation request require its exact version.
    /// Consecutive local status changes can instead validate their original
    /// occurrence when the preceding change has finished.
    func saveFromUI(_ item: PlanItem, replacing original: PlanItem?, reason: String = "",
                    version: UUID? = nil, verifyBeforeCommit: @MainActor () throws -> Void = {}) async throws {
        try await writes.run {
            if let version {
                guard version == generation else { throw Config.stale }
            } else {
                guard let original, original.origin != .omniFocus,
                      item.status != original.status,
                      try PlanWorkflow.updating(original, status: item.status, now: item.completed ?? .now) == item
                else { throw Config.stale }
            }
            try validateTaskEdit(item, replacing: original)
            let update = try taskChange(item, replacing: original, reason: reason)
            try await publishPrepared(update.build, operation: .save) {
                try verifyBeforeCommit()
                try update.checkLinks?()
            }
            logHierarchyChange(item, original: original)
        }
    }

    private func persistTask(_ item: PlanItem, replacing original: PlanItem?, reason: String,
                             verifyBeforeCommit: () throws -> Void = {}) throws {
        let update = try taskChange(item, replacing: original, reason: reason)
        try publish(update.build(), operation: .save) {
            try verifyBeforeCommit()
            try update.checkLinks?()
        }
        logHierarchyChange(item, original: original)
    }

    private func taskChange(_ item: PlanItem, replacing original: PlanItem?, reason: String) throws
        -> TaskChange {
        guard issue == nil else { throw Config.unavailable }
        try WeekSchedule.checkReason(reason)
        try PlanPolicy.validateDate(item.planned)
        var next = items
        var updated = item
        if let parentID = item.localParentID, parentID != original?.localParentID {
            guard item.origin == .local, let parent = items.first(where: { $0.id == parentID }),
                  parent.origin == .local, item.id != parent.id else { throw LocalTaskTree.Rule.invalid }
            guard parent.scheduleParts == nil else { throw Config.editParts }
            guard parent.localRepeat == nil else { throw LocalRepeatPolicy.invalid }
            guard LocalTaskTree.open(parent.status) else { throw LocalTaskTree.Rule.inactive }
            guard parent.project?.id == item.project?.id else { throw LocalTaskTree.Rule.project }
        }
        var checkLinks: (@Sendable () throws -> Void)?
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
                allowed.plannedClock = item.plannedClock
                allowed.schedulePinned = item.schedulePinned
                allowed.durationDays = item.durationDays
                allowed.actualMinutes = item.actualMinutes
                allowed.workLog = item.workLog
                if allowed.materials != item.materials {
                    let addition = (item.materials ?? []).contains { !(original.materials ?? []).contains($0) }
                    guard !addition || ExistingTaskLink.canAttach(original, catalog: catalog) else { throw Config.remoteOnly }
                    try taskLinks.checkRevision()
                    checkLinks = taskLinks.reviewRevisionCheck()
                    allowed.materials = item.materials
                }
                guard allowed == item else { throw Config.remoteOnly }
            }
            if updated.planned == nil { updated.plannedClock = nil }
            try schedule(&updated, previous: original.planned, reason: reason.clean, at: Date())
            next[index] = updated
        } else {
            guard item.origin != .omniFocus else { throw Config.remoteOnly }
            guard item.original == nil, item.moves.isEmpty, item.progressLog == nil else { throw Config.stale }
            checkLinks = try checkCreationCapacity(remote: false)
            if updated.planned == nil { updated.plannedClock = nil }
            try schedule(&updated, previous: nil, reason: reason.clean, at: Date())
            if updated.localParentID == nil { next.insert(updated, at: .zero) }
            else { next.append(updated) }
        }
        if updated.scheduleParts != nil, original?.scheduleParts != updated.scheduleParts ||
            original?.due != updated.due || original?.localParentID != updated.localParentID {
            try GanttDateBounds.timeBlock(for: updated, items: next, catalog: catalog).validateParts(for: updated)
        }
        if let original, original.changesLocalBounds(updated) {
            try GanttDateBounds.Index(timeBlocks: next, catalog: nil).checkTightenedPartDeadlines(previous: items)
        }
        let nextDependencies = updated.status.countsAsWork
            ? dependencies
            : PlanDependencyValidator.pruning(removedIDs: [updated.id], from: dependencies)
        let future = try LocalRepeatPolicy.successor(before: original, after: updated)
        return try taskSnapshot(next, dependencies: nextDependencies,
                                occurrences: future.map { [(updated, $0)] } ?? [], checkLinks: checkLinks)
    }

    private func logHierarchyChange(_ item: PlanItem, original: PlanItem?) {
        if item.localParentID != original?.localParentID {
            Config.log.info("Saved local task hierarchy, nested=\(item.localParentID != nil)")
        }
    }

    /// A pin changes only the scheduling policy of the exact reservation.
    /// Rebuilding its clock here could move it after a time zone change.
    func toggleSchedulePin(_ item: PlanItem, partID: UUID?, version: UUID) throws {
        try checkRevision(version)
        guard item.isUnfinished, item.planned != nil,
              let index = items.firstIndex(where: { $0.id == item.id }), items[index] == item
        else { throw Config.stale }
        let work = try preferences.workScope.resolve(catalog: catalog)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        guard work.includes(item) else { throw PlanWorkScope.outside }
        var next = items
        if var parts = item.scheduleParts {
            guard let partID, let segment = parts.firstIndex(where: { $0.id == partID })
            else { throw Config.stale }
            parts[segment].schedulePinned = parts[segment].schedulePinned == true ? nil : true
            next[index].scheduleParts = parts
        } else {
            guard partID == nil else { throw Config.stale }
            next[index].schedulePinned = item.schedulePinned == true ? nil : true
        }
        try publish(snapshot(items: next), operation: .save)
        Config.log.info("Toggled schedule pin, segmented=\(partID != nil, privacy: .public)")
    }

    @discardableResult
    func saveScheduleParts(_ parts: [PlanSchedulePart], for original: PlanItem, version: UUID,
                           reason: String, estimate: Int? = nil,
                           checking lags: GanttLagArchive.Snapshot? = nil) throws -> PlanItem {
        try checkRevision(version)
        guard original.isUnfinished, items.contains(original),
              !items.contains(where: { $0.localParentID == original.id }) else { throw Config.stale }
        var next = original
        if let estimate {
            guard PlanCapacitySettings.estimatedRange.contains(estimate) else { throw PlanPolicy.invalid }
            next.estimatedMinutes = estimate
        }
        try next.setScheduleParts(parts)
        guard next != original else { return original }
        try persistTask(next, replacing: original, reason: reason) {
            if let lags {
                guard lags.version == generation else { throw GanttLagPolicy.stale }
                try GanttLagArchive(home: home).check(lags)
            }
        }
        guard let saved = items.first(where: { $0.id == original.id }) else { throw Config.stale }
        Config.log.info("Updated task schedule, segments=\(parts.count, privacy: .public)")
        return saved
    }

    private enum PartReviewPolicy {
        static let reason = "收尾核对已过时段"
        static let linked = Problem("首段与 Apple 日历仍有关联或待核对。请先在日历同步中核对并解除关联，原时段和用时未变。")
    }

    /// Archive the original interval, release just that reservation and record
    /// any actual work together. A new reservation always has its own preview.
    @discardableResult
    func resolveMissedPart(_ request: MissedPartReview, choice: MissedPartReview.Choice,
                           omniEnabled: Bool, now: Date = .now) throws -> PlanItem {
        try checkRevision(request.version)
        let original = request.item
        let visibleCatalog = omniEnabled ? catalog : nil
        let scope = try preferences.workScope.resolve(catalog: visibleCatalog)
        guard !scope.unavailable else { throw PlanWorkScope.unavailable }
        guard scope.includes(original) else { throw PlanWorkScope.outside }
        guard items.contains(original), original.origin != .omniFocus,
              GanttMove.Access(catalog: visibleCatalog, items: items).canSchedule(original)
        else { throw Config.stale }
        let updated = try request.applying(choice, now: now)
        guard updated != original else { return original }
        let changedFirst = original.scheduleParts?.first != updated.scheduleParts?.first
        if changedFirst {
            // Calendar receipts identify an execution, not a segment. Never
            // let a subsequent sync retarget the old event to the new first row.
            let calendar = CalendarSyncStore(home: home)
            try calendar.withExclusiveSync {
                let receipts = try calendar.read()
                if let link = receipts.value.links[original.reviewIdentity], link.status != .detached {
                    Config.log.notice("Rejected first reservation change with existing calendar link")
                    throw PartReviewPolicy.linked
                }
                try persistTask(updated, replacing: original, reason: PartReviewPolicy.reason) {
                    try calendar.check(receipts)
                    guard request.part.uses(.current) else { throw Config.partZone }
                }
            }
        } else {
            try persistTask(updated, replacing: original, reason: PartReviewPolicy.reason) {
                guard request.part.uses(.current) else { throw Config.partZone }
            }
        }
        guard let saved = items.first(where: { $0.id == original.id }) else { throw Config.stale }
        Config.log.info("Reviewed elapsed reservation, first=\(changedFirst), completed=\(saved.status == .done)")
        return saved
    }

    /// Progress, an optional actual interval and explicit local completion
    /// share one revision. Neither planning nor external task fields are edited.
    @discardableResult
    func recordProgress(_ request: PlanProgressRequest, summary: String, next: String,
                        session: PlanWorkSession? = nil, editing: UUID? = nil, complete: Bool = false,
                        omniEnabled: Bool, now: Date = .now) throws -> PlanItem {
        try checkRevision(request.version)
        let original = request.item
        guard let index = items.firstIndex(where: { $0.id == original.id }),
              items[index] == original,
              PlanProgressRequest.eligible(original, omniEnabled: omniEnabled, catalog: catalog)
        else { throw PlanProgressPolicy.stale }
        let work = try preferences.workScope.resolve(catalog: omniEnabled ? catalog : nil)
        guard !work.unavailable else { throw PlanWorkScope.unavailable }
        guard work.includes(original) else { throw PlanWorkScope.outside }
        var updated = try request.applying(summary: summary, next: next, session: session,
                                           editing: editing, now: now)
        if complete {
            guard editing == nil, original.origin != .omniFocus,
                  PlanCalendarMark(item: original, today: now).toggleTarget == .done
            else { throw PlanProgressPolicy.stale }
            updated = try PlanWorkflow.updating(updated, status: .done, now: now)
        }
        guard updated != original else { return original }
        var revised = items
        revised[index] = updated
        let future = try LocalRepeatPolicy.successor(before: original, after: updated)
        let change = try taskSnapshot(revised, dependencies: dependencies,
                                      occurrences: future.map { [(updated, $0)] } ?? [])
        try publish(change.build(), operation: .save) { try change.checkLinks?() }
        Config.log.info("Saved local progress, time=\(session != nil), edit=\(editing != nil)")
        return updated
    }

    @discardableResult
    func recordWork(_ session: PlanWorkSession, for original: PlanItem, version: UUID) throws -> PlanItem {
        try checkRevision(version)
        guard !original.missing, items.contains(original) else { throw Config.stale }
        var next = original
        try next.recordWork(session)
        guard next != original else { return original }
        try save(next, replacing: original)
        Config.log.info("Added a task time record")
        return next
    }

    @discardableResult
    func removeWork(_ id: UUID, for original: PlanItem, version: UUID) throws -> PlanItem {
        try checkRevision(version)
        guard !original.missing, let index = items.firstIndex(of: original) else { throw Config.stale }
        var next = original
        try next.removeWork(id)
        // Derive any detached progress link here, never accept a replacement
        // progress log through the general external-task editor.
        var revised = items
        revised[index] = next
        try publish(snapshot(items: revised), operation: .save)
        Config.log.info("Removed a task time record")
        return next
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
                                             catalog: omniEnabled ? latest.catalog : nil, constraintCatalog: latest.catalog)
                _ = try board.preview(draft)
            }
            if bytes != baseline {
                syncActivity.clear()
                weekRecorder?.invalidate()
            }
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

    // Capture immutable bytes for the footer scan without blocking the main actor on disk I/O.
    func reviewRevisionCheck() -> @Sendable () throws -> Void {
        { [home, baseline] in
            guard try File(home: home).read() == baseline else { throw Config.stale }
        }
    }

    /// Looking for a note must not initialize the editor, capture a weekly
    /// baseline or decode a large plan on the main actor. Only reuse a
    /// validated projection while the archive is byte-for-byte unchanged.
    struct SearchSnapshot: Sendable {
        let version = UUID()
        let items: [PlanItem]
        let work: PlanWorkScope
        let catalog: OmniCatalog?
        let digest: Data
        private let bytes: Data?

        private init(_ archive: Archive, bytes: Data?) {
            self.bytes = bytes
            items = archive.items
            work = archive.preferences.workScope
            catalog = archive.catalog
            digest = ReportSourceStamp.digest(bytes)
        }

        static func read(home: URL, cached: Self? = nil) throws -> Self {
            try Task.checkCancellation()
            let file = try File(home: home)
            let bytes = try file.read()
            if let cached, cached.bytes == bytes { return cached }
            let archive = try bytes.map { try JSONDecoder().decode(Archive.self, from: $0) }
                ?? Archive(weeks: [], catalog: nil)
            try Task.checkCancellation()
            guard try file.read() == bytes else { throw Config.stale }
            return Self(archive, bytes: bytes)
        }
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
        fileprivate let generated: PlanItem?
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
        let generated = item.localRepeat.flatMap { rule in
            items.first { $0.localRepeat?.seriesID == rule.seriesID && $0.isUnfinished }
        }
        Config.log.info("Weekly follow-up status saved")
        return FollowUpUndo(before: item, after: next, generated: generated, version: generation)
    }

    func undoFollowUp(_ token: FollowUpUndo, draft: WeekScheduleDraft) throws {
        guard !draft.contains(token.id) else { throw Config.pendingAssignment }
        try checkRevision(token.version)
        if let generated = token.generated {
            guard !draft.contains(generated.id) else { throw Config.pendingAssignment }
            guard let source = items.firstIndex(of: token.after),
                  let occurrence = items.firstIndex(of: generated), occurrence != source else { throw Config.stale }
            var restored = items
            restored[source] = token.before
            restored.remove(at: occurrence)
            let calendar = CalendarSyncStore(home: home)
            try calendar.withExclusiveSync {
                let receipts = try calendar.read()
                guard receipts.value.links[generated.reviewIdentity] == nil else { throw Config.stale }
                try publish(snapshot(items: restored), operation: .save) { try calendar.check(receipts) }
            }
        } else {
            try save(token.before, replacing: token.after)
        }
        Config.log.info("Weekly follow-up status restored")
    }

    func saveWeek(start: Date, notes: WeekNotes, version: UUID) throws {
        try checkWeek(start, version: version)
        try notes.validate()
        var updated = weeks
        if let index = updated.firstIndex(where: { $0.start == start }) {
            updated[index].notes = notes
        } else {
            var snapshot = try WeekSnapshot.capture(items: items, start: start, at: Date(),
                                                    catalog: catalog, settings: preferences.effectiveCapacity)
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
                                     catalog: omniEnabled ? catalog : nil, constraintCatalog: catalog)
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
            guard updated[index].scheduleParts == nil else { throw Config.editParts }
            if previous < nextStart { leavingSource = true }
            updated[index].planned = target
            try schedule(&updated[index], previous: previous, reason: explanation, at: timestamp)
        }
        if leavingSource && !weeks.contains(where: { $0.start == start }) {
            history.append(try WeekSnapshot.capture(items: items, start: start, at: timestamp,
                                                    catalog: catalog, settings: preferences.effectiveCapacity))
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
        let nextDependencies = PlanDependencyValidator.pruning(removedIDs: [item.id], from: dependencies)
        try publish(snapshot(items: next, dependencies: nextDependencies), operation: .remove)
        if lifted > .zero { Config.log.info("Promoted local tasks after removal, count=\(lifted)") }
    }

    /// Owned by the open sync detail only. Keep original offsets so undo
    /// restores interleaved records without sorting or rewriting live tasks.
    struct MissingUndo {
        fileprivate let removed: [(offset: Int, item: PlanItem)]
        fileprivate let links: [TaskLink]
        fileprivate let dependencies: [PlanDependency]
        fileprivate let headings: ProjectHeadings?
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
        let priorDependencies = dependencies
        let priorHeadings = preferences.projectHeadings
        let retainedDependencies = PlanDependencyValidator.pruning(removedIDs: selected, from: priorDependencies)
        try commitMissing(retained, dependencies: retainedDependencies, version: preview.version)
        Config.log.info("Cleaned missing copies, count \(removed.count, privacy: .public)")
        return MissingUndo(removed: removed, links: links, dependencies: priorDependencies,
                           headings: priorHeadings, version: generation)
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
        var previous = preferences
        previous.projectHeadings = token.headings
        try commitMissing(restored, dependencies: token.dependencies, version: token.version, preferences: previous)
        Config.log.info("Restored missing copies, count \(token.count, privacy: .public)")
    }

    private func commitMissing(_ next: [PlanItem], dependencies nextDependencies: [PlanDependency], version: UUID,
                               preferences: PlanPreferences? = nil) throws {
        try Task.checkCancellation()
        let updated = try snapshot(items: next, preferences: preferences, dependencies: nextDependencies)
        do {
            let lease = try OmniWriteCheckpoint(home: home).acquire()
            defer { withExtendedLifetime(lease) {} }
            guard try lease.pending() == nil else { throw OmniWritePolicy.pending }
            guard try AwaitJournal(home: home).read().pending == nil else { throw AwaitJournal.Policy.stale }
            let data = try Self.encoded(updated)
            let file = try File(home: home)
            // Link writers use this same directory lock. Keep their final
            // revision check and the plan compare-and-replace inseparable.
            try file.exclusively {
                weekRecorder?.capture(self, lockedPlan: file)
                try Task.checkCancellation()
                guard issue == nil, generation == version else { throw Config.stale }
                guard try lease.pending() == nil else { throw OmniWritePolicy.pending }
                try taskLinks.checkRevision()
                try commitLocked(data, schema: updated.schema, file: file)
            }
            install(updated, baseline: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Config.log.error("Missing copy commit rejected")
            throw error as? Problem ?? Config.failed
        }
    }

    /// Pin the action shown in the confirmation. A later sync must never turn
    /// a request to remove leftover history into a full plan deletion.
    struct RemoteCleanup: Equatable {
        let version: UUID
        let historyOnly: Bool
    }

    var remoteCleanup: RemoteCleanup? {
        guard issue == nil, baseline != nil else { return nil }
        return RemoteCleanup(version: generation, historyOnly: lastSync == nil)
    }

    @discardableResult
    func clearRemote() throws -> Bool {
        try clearRemote(RemoteCleanup(version: generation, historyOnly: false))
    }

    @discardableResult
    func clearRemote(_ request: RemoteCleanup) throws -> Bool {
        guard issue == nil else { throw Config.unavailable }
        let lease = try OmniWriteCheckpoint(home: home).acquire()
        defer { withExtendedLifetime(lease) {} }
        guard try lease.pending() == nil else { throw OmniWritePolicy.pending }
        let journal = AwaitJournal(home: home)
        guard try journal.read().pending == nil else { throw AwaitJournal.Policy.stale }
        guard request == remoteCleanup else { throw Config.stale }
        if request.historyOnly {
            guard lastSync == nil, catalog == nil else { throw Config.stale }
            try checkRevision(request.version)
            Config.log.info("Retrying local OmniFocus history cleanup without modifying plans")
            return clearRemoteHistory(journal)
        }
        let removedIDs = Set(items.lazy.filter { $0.origin == .omniFocus }.map(\.id))
        let next = items.filter { $0.origin != .omniFocus }
        let sanitized = weeks.map { $0.removingRemote() }
        let nextDependencies = PlanDependencyValidator.pruning(removedIDs: removedIDs, from: dependencies)
        var retained = preferences
        retained.savedCustomers = nil
        retained.weeklyProjectGoals = ProjectWeeklyGoals.localOnly(retained.weeklyProjectGoals, items: next)
        retained.projectHeadings = try retained.projectHeadings?.retainingTasks(next, catalog: nil)
        if var focus = retained.weeklyFocus {
            for (key, ids) in focus {
                let filtered = ids.filter { !removedIDs.contains($0) }
                if filtered.isEmpty { focus.removeValue(forKey: key) } else { focus[key] = filtered }
            }
            retained.weeklyFocus = focus.isEmpty ? nil : focus
        }
        try publish(.init(items: next, preferences: retained, weeks: sanitized, catalog: nil,
                          dependencies: nextDependencies), operation: .clearRemote)
        syncActivity.clear()
        return clearRemoteHistory(journal)
    }

    // Each file holds its own directory lock. Recheck the cleared plan inside
    // that lock so a newer sync cannot lose its history between commits.
    private func clearRemoteHistory(_ journal: AwaitJournal) -> Bool {
        let check = reviewRevisionCheck()
        var cleared = true
        do {
            try journal.clearHistory(checking: check)
            try FollowUpLedger.clear(home: home, checking: check)
        } catch {
            Config.log.error("Remote cache cleared, waiting history cleanup failed")
            cleared = false
        }
        do { try ProjectDossierHistory.clear(home: home, checking: check) }
        catch {
            Config.log.error("Remote cache cleared, dossier history cleanup failed")
            cleared = false
        }
        do {
            try WeekBaselineArchive(home: home).clearRemote(checking: check)
            weekRecorder?.invalidate()
            captureWeekIfNeeded()
        }
        catch {
            Config.log.error("Remote cache cleared, weekly baseline cleanup failed")
            cleared = false
        }
        do {
            try GoalArchive(home: home).clearRemote(checking: check)
            try check()
            try GoalTaskLinkJournal(home: home).clearRemote(checking: check)
            GoalStore.externalDataCleared(in: home, succeeded: true)
        }
        catch {
            GoalStore.externalDataCleared(in: home, succeeded: false)
            Config.log.error("Remote cache cleared, goal remote evidence cleanup failed")
            cleared = false
        }
        if cleared { Config.log.info("Verified local OmniFocus history cleanup") }
        return cleared
    }

    func setCustomerDirectories(_ folders: [CustomerDirectory], customer: String, version: UUID) throws {
        try checkRevision(version)
        guard TaskLinkPolicy.validID(customer), let catalog,
              try OmniFolderIndex(catalog: catalog, work: preferences.workScope.resolve(catalog: catalog))
                .projectIDs(in: customer) != nil else { throw OmniFolderIndex.unavailable }
        var updated = directories
        updated[customer] = folders.isEmpty ? nil : folders
        try CustomerDirectory.validate(updated)
        guard updated != directories else { return }
        try publish(snapshot(directories: updated), operation: .directory)
    }

    @discardableResult
    func setMaterial(_ material: TaskMaterial, on task: PlanItem, linked: Bool, version: UUID,
                     verifyBeforeCommit: () throws -> Void = {}) throws -> PlanItem {
        try changeMaterials(linked ? .append([material]) : .remove(material), on: task, version: version,
                            verifyBeforeCommit: verifyBeforeCommit)
    }

    enum MaterialChange {
        case append([TaskMaterial])
        case remove(TaskMaterial)
    }

    /// One validated mutation and one archive publish, including multi-selection.
    @discardableResult
    func changeMaterials(_ change: MaterialChange, on task: PlanItem, version: UUID,
                         verifyBeforeCommit: () throws -> Void = {}) throws -> PlanItem {
        let (archive, item) = try changedMaterials(change, on: task, version: version)
        try publish(archive, operation: .material, verifyBeforeCommit: verifyBeforeCommit)
        return item
    }

    private func changedMaterials(_ change: MaterialChange, on task: PlanItem, version: UUID) throws -> (Archive, PlanItem) {
        if case .append(let links) = change {
            guard !links.isEmpty, links.count <= MaterialPolicy.perTask else { throw MaterialPolicy.invalid }
        }
        try checkRevision(version)
        guard let i = items.firstIndex(where: { $0.id == task.id }), items[i] == task else { throw Config.stale }
        if task.origin == .omniFocus { try taskLinks.checkRevision() }
        var next = items
        switch change {
        case .append(let links):
            guard task.origin != .omniFocus || ExistingTaskLink.canAttach(task, catalog: catalog)
            else { throw Config.remoteOnly }
            try next[i].appendMaterials(links)
        case .remove(let material):
            try material.validate()
            guard var links = task.materials, let index = links.firstIndex(of: material) else { throw Config.stale }
            links.remove(at: index)
            next[i].materials = links.isEmpty ? nil : links
        }
        return (try snapshot(items: next), next[i])
    }

    func setProjectDocument(_ key: EntryKey, projectID: String, linked: Bool, version: UUID) throws {
        if let updated = try changedProjectDocument(key, projectID: projectID, linked: linked, version: version) {
            try publish(updated, operation: .projectDocument)
        }
    }

    private func changedProjectDocument(_ key: EntryKey, projectID: String, linked: Bool, version: UUID) throws -> Archive? {
        guard TaskLinkPolicy.validID(projectID), let catalog,
              catalog.projects.contains(where: { $0.id == projectID }) ||
              (!linked && projectDocuments[projectID] != nil) else { throw Config.unknownProject }
        try checkRevision(version)
        var keys = projectDocuments[projectID] ?? []
        guard keys.contains(key) != linked else { return nil }
        if linked { keys.append(key) }
        else { keys.removeAll { $0 == key } }
        var updated = projectDocuments
        updated[projectID] = keys.isEmpty ? nil : keys
        return try snapshot(documents: updated)
    }

    enum CompanionDestination {
        case task(PlanItem)
        case project(String)
    }

    /// A companion draft is already a durable note. Only publish the link
    /// if the saved file, authorization and both plan revisions still match.
    func linkCompanionNote(_ key: EntryKey, to target: CompanionDestination, version: UUID,
                           verifyDocument: @escaping @Sendable () throws -> Void,
                           verifyAccess: () throws -> Void) async throws {
        let archive: Archive
        switch target {
        case .task(let task):
            archive = try changedMaterials(.append([.init(key: key, anchor: nil)]), on: task, version: version).0
        case .project(let id):
            guard let updated = try changedProjectDocument(key, projectID: id, linked: true, version: version)
            else { throw Config.stale }
            archive = updated
        }
        let links = taskLinks.reviewRevisionCheck()
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let bytes = try Self.encoded(archive)
            try Task.checkCancellation()
            try verifyDocument()
            return bytes
        }
        let bytes = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        try Task.checkCancellation()
        let file = try File(home: home)
        try file.exclusively {
            weekRecorder?.capture(self, lockedPlan: file)
            guard issue == nil, generation == version else { throw Config.stale }
            try links()
            try verifyAccess()
            try Task.checkCancellation()
            try commitLocked(bytes, schema: archive.schema, file: file)
        }
        install(archive, baseline: bytes)
    }

    func mergeSnapshot(_ snapshot: OmniSnapshot, links: [TaskLink], at: Date = Date(),
                       source: OmniSyncActivity.Source = .manual) throws {
        try snapshot.catalog.validate(records: snapshot.items)
        // A host without plannedDate reports null even for scheduled tasks.
        // Never interpret that downgrade as a command to erase existing days,
        // local overrides and clock times. Absent IDs still follow missing rules.
        if snapshot.catalog.capabilities?.planned == false {
            let incoming = Set(snapshot.catalog.taskIDs)
            guard !snapshot.items.contains(where: { $0.planned != nil }),
                  !items.contains(where: { item in
                      item.remotePlan != nil && item.remoteID.map(incoming.contains) == true
                  }) else {
                Config.log.warning("Missing host plannedDate support, refused destructive schedule downgrade")
                throw Config.planFieldLost
            }
        }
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
                next[index].plannedClock = nil
                next[index].schedulePinned = nil
                next[index].estimatedMinutes = nil
                next[index].actualMinutes = nil
                next[index].workLog = nil
                next[index].progressLog = nil
                next[index].original = nil
                next[index].moves = []
            } else if catalog != nil, arrivals.contains(id) {
                // Ambiguous history cannot be charged to a fresh instance.
                // Keep the last coherent archive until the source is reconciled.
                try OmniSafety.checkAmbiguousTime(next[index])
                next[index].reviewID = UUID()
                next[index].schedulePinned = nil
                next[index].estimatedMinutes = nil
                uncertain += 1
            }
            // A recurring source reuses its external ID. Only the same
            // execution may carry a schedule across a change of time zone.
            let previousInstant = next[index].reviewIdentity == items[index].reviewIdentity
                ? self.catalog?.plannedDates?[id] : nil
            try update(&next[index], record: record, link: associations[id], at: at, previousInstant: previousInstant)
        }
        guard next.count + byID.count <= PlanPolicy.maxItems else { throw Config.full }
        for record in records where byID[record.id] != nil {
            var item = PlanItem(title: record.title, origin: .omniFocus)
            item.remoteID = record.id
            try update(&item, record: record, link: associations[record.id], at: at)
            if let timeline = timelines[record.id] {
                item.reviewID = timeline.reviewIdentity
                item.planned = timeline.planned
                item.plannedClock = timeline.plannedClock
                item.estimatedMinutes = timeline.estimatedMinutes
                item.actualMinutes = timeline.actualMinutes
                item.workLog = timeline.workLog
                item.progressLog = timeline.progressLog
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
        let invalidDepNodes = Set(next.lazy.filter { $0.missing || !$0.status.countsAsWork }.map(\.id))
        let nextDependencies = PlanDependencyValidator.pruning(removedIDs: invalidDepNodes, from: dependencies)
        // Preserve both sources and allow removing individual links even after a remote reorder.
        if !nextDependencies.isEmpty, GanttDependencyGraph(items: next, catalog: catalog, explicit: nextDependencies).hasCycle {
            Config.log.warning("Merged task dependency cycle detected, disabling schedule cascades")
        }
        var retained = preferences.retainingFocus(in: next)
        retained.projectHeadings = try retained.projectHeadings?.retainingTasks(next, catalog: catalog)
        try publish(.init(items: next, preferences: retained, lastSync: at, weeks: weeks,
                          catalog: catalog, projectDocuments: projectDocuments,
                          dependencies: nextDependencies, directories: directories), operation: .merge)
        syncActivity.record(before: priorItems, beforeCatalog: priorCatalog, after: next, afterCatalog: catalog,
                            firstRead: firstRead, at: at, source: source)
        if uncertain > .zero {
            Config.log.warning("Detached uncertain recurring reviews, count \(uncertain, privacy: .public)")
        }
        if !timelines.isEmpty {
            Config.log.info("Preserved schedules for \(timelines.count, privacy: .public) completed occurrences")
        }
    }

    private func update(_ item: inout PlanItem, record: OmniPlanRecord?, link: TaskLink?, at: Date,
                        previousInstant: Date? = nil) throws {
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
        let calendar = PlanPolicy.calendar
        let remote = record.planned.map(calendar.startOfDay)
        if item.remotePlan != remote {
            // The archive stores midnight in the import zone. A different
            // midnight alone is not evidence that the host rescheduled.
            if let baseline = item.remotePlan, let remote, let previousInstant,
               calendar.startOfDay(for: previousInstant) == remote {
                if item.planned != baseline {
                    // Keep local overrides verbatim, including an explicit
                    // clear. The archive does not specify their original zone.
                    item.remotePlan = remote
                    return
                }
                if item.moves.isEmpty {
                    // Rebase a pristine timeline without fabricating a move.
                    item.remotePlan = remote
                    item.planned = remote
                    item.original = remote
                    return
                }
                // The terminal move owns this value. Do not rewrite the chain
                // or manufacture an override when its displayed day is valid.
                if calendar.startOfDay(for: baseline) == remote { return }
            }
            let previous = item.planned
            item.remotePlan = remote
            item.planned = remote
            if previous != remote { item.schedulePinned = nil }
            if remote == nil { item.plannedClock = nil }
            try schedule(&item, previous: previous, reason: Config.remoteMove, at: at, source: .sync)
        }
    }

    private enum ScheduleSource { case manual, sync }

    private func schedule(_ item: inout PlanItem, previous: Date?, reason: String, at: Date,
                          source: ScheduleSource = .manual) throws {
        let calendar = PlanPolicy.calendar
        let to = item.planned.map(calendar.startOfDay)
        if to == nil { item.schedulePinned = nil }
        if previous.map(calendar.startOfDay) == to {
            if let first = item.scheduleParts?.first, first.day != previous { throw Config.partZone }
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

    private struct Installation: Sendable {
        let preferences: PlanPreferences
        let changedMaterials: TaskMaterialIndex?

        init(_ snapshot: Archive, previous: [PlanItem]) {
            preferences = snapshot.preferences.retainingFocus(in: snapshot.items)
            changedMaterials = previous == snapshot.items ? nil : TaskMaterialIndex(items: snapshot.items)
        }
    }

    private func install(_ snapshot: Archive, baseline: Data?, prepared: Installation? = nil) {
        let changes = prepared ?? Installation(snapshot, previous: items)
        if smartBatchUndo != nil { smartBatchUndo = nil }
        generation = UUID()
        self.baseline = baseline
        installedSchema = snapshot.schema
        if weeks != (snapshot.weeks ?? []) { weeks = snapshot.weeks ?? [] }
        if preferences != changes.preferences { preferences = changes.preferences }
        if lastSync != snapshot.lastSync { lastSync = snapshot.lastSync }
        if catalog != snapshot.catalog {
            headingDirectory = ProjectHeadingDirectory(catalog: snapshot.catalog)
            catalog = snapshot.catalog
        }
        if projectDocuments != (snapshot.projectDocuments ?? [:]) { projectDocuments = snapshot.projectDocuments ?? [:] }
        if dependencies != (snapshot.dependencies ?? []) { dependencies = snapshot.dependencies ?? [] }
        if directories != (snapshot.directories ?? [:]) { directories = snapshot.directories ?? [:] }
        if let changedMaterials = changes.changedMaterials {
            materialIndex = changedMaterials
            items = snapshot.items
        }
        captureWeekIfNeeded()
    }

    private nonisolated static func encoded(_ snapshot: Archive) throws -> Data {
        try snapshot.validate()
        // Do not duplicate selected text in plans.json. Old archives with
        // cached links are read normally and normalized on the next save.
        var persisted = snapshot
        ExistingTaskLink.project([], onto: &persisted.items)
        let data = try JSONEncoder().encode(persisted)
        guard data.count <= Config.maxBytes else { throw Config.full }
        return data
    }

    /// Both files share the plan directory lock. Preserve the first pre-upgrade
    /// revision verbatim, even if the schema drops back after removing tasks.
    /// Preserve the historical ordering and per-feature refusal reasons. A
    /// single change may cross several thresholds, all from the same bytes.
    private func preserveUpgrades(schema: Int, file: File) throws {
        guard let baseline, schema > installedSchema else { return }
        var validated: (bytes: Data, schema: Int)?

        func preserve<Backup: LocalArchivePolicy>(_ policy: Backup.Type, before threshold: Int) throws {
            guard installedSchema < threshold, threshold <= schema else { return }
            guard try file.read() == baseline else { throw Config.stale }
            do {
                let backup = try file.siblingLocked(policy, home: home)
                if let existing = try backup.read() {
                    // One upgrade can leave identical originals in several
                    // slots. Only reuse a validation of the exact same bytes.
                    if validated?.bytes != existing {
                        validated = (existing, try JSONDecoder().decode(Archive.self, from: existing).schema)
                    }
                    guard let validated, validated.schema < threshold else { throw Backup.unavailable }
                } else {
                    try backup.replaceLocked(baseline, replacing: nil)
                    guard try backup.read() == baseline else { throw Backup.unavailable }
                    Config.log.info("Preserved plan archive before schema \(threshold, privacy: .public)")
                }
            } catch {
                Config.log.error("Plan upgrade stopped before schema \(threshold, privacy: .public)")
                throw Backup.unavailable
            }
        }

        try preserve(PlanGoalUpgradeBackup.self, before: Config.goalSchema)
        try preserve(PlanProgressUpgradeBackup.self, before: Config.progressSchema)
        try preserve(PlanPinUpgradeBackup.self, before: Config.pinSchema)
        try preserve(PlanSessionUpgradeBackup.self, before: Config.sessionSchema)
        try preserve(MaterialUpgradeBackup.self, before: Config.materialSchema)
        try preserve(PlanUpgradeBackup.self, before: Config.scheduledSchema)
        try preserve(PlanHeadingUpgradeBackup.self, before: Config.headingSchema)
        try preserve(PlanRepeatUpgradeBackup.self, before: Config.repeatSchema)
    }

    private func commitLocked(_ data: Data, schema: Int, file: File) throws {
        try preserveUpgrades(schema: schema, file: file)
        try file.replaceLocked(data, replacing: baseline)
    }

    /// Construct, validate, encode and synchronize a private candidate away
    /// from the UI. Only the final compare and rename may publish a plan.
    private func publishPrepared(_ build: @escaping BuildArchive, operation: Operation,
                                 verifyBeforeCommit: @MainActor () throws -> Void) async throws {
        let trace = UUID().uuidString
        let version = generation, zone = TimeZone.current
        Config.log.info("Preparing plan \(operation.rawValue, privacy: .public) \(trace, privacy: .public)")
        do {
            let file = try File(home: home)
            let identity = try file.directoryID()
            let work = Task.detached(priority: .userInitiated) { [home, items] in
                try Task.checkCancellation()
                let snapshot = try build()
                let bytes = try Self.encoded(snapshot)
                try Task.checkCancellation()
                let changes = Installation(snapshot, previous: items)
                let destination = try File(home: home)
                guard try destination.directoryID() == identity else { throw Config.stale }
                return (snapshot, changes, try destination.stagePlan(bytes))
            }
            let (snapshot, changes, stage) = try await withTaskCancellationHandler(
                operation: { try await work.value }, onCancel: { work.cancel() })
            try Task.checkCancellation()
            guard issue == nil, generation == version, zone == TimeZone.current else { throw Config.stale }
            try file.exclusively {
                weekRecorder?.capture(self, lockedPlan: file)
                try verifyBeforeCommit()
                try Task.checkCancellation()
                guard issue == nil, generation == version, zone == TimeZone.current else { throw Config.stale }
                try preserveUpgrades(schema: snapshot.schema, file: file)
                try Task.checkCancellation()
                try file.installPlanLocked(stage, replacing: baseline)
            }
            // A cancellation after rename must never leave RAM behind disk.
            install(snapshot, baseline: stage.bytes, prepared: changes)
            Config.log.info("Plan commit \(trace, privacy: .public) finished, count \(snapshot.items.count, privacy: .public)")
        } catch is CancellationError {
            Config.log.info("Cancelled plan commit \(trace, privacy: .public)")
            throw CancellationError()
        } catch {
            Config.log.error("Plan commit failed \(trace, privacy: .public)")
            throw error as? Problem ?? Config.failed
        }
    }

    private func publish(_ snapshot: Archive, operation: Operation,
                         checking lags: GanttLagArchive.Snapshot? = nil,
                         verifyBeforeCommit: () throws -> Void = {}) throws {
        let trace = UUID().uuidString
        Config.log.info("Plan \(operation.rawValue, privacy: .public) started \(trace, privacy: .public)")
        do {
            let data = try Self.encoded(snapshot)
            let file = try File(home: home)
            try file.exclusively {
                // Keep the pre-edit plan on a week change, before the final
                // authorization, cancellation and receipt checks.
                weekRecorder?.capture(self, lockedPlan: file)
                if let lags {
                    guard lags.version == generation else { throw GanttLagPolicy.stale }
                    try GanttLagArchive(home: home).check(lags)
                }
                // Compare related receipts under the same directory lock. The
                // verifier may only read baselines, never acquire another lock.
                try verifyBeforeCommit()
                try commitLocked(data, schema: snapshot.schema, file: file)
            }
            install(snapshot, baseline: data)
            Config.log.info("Plan commit \(trace, privacy: .public) finished, count \(snapshot.items.count, privacy: .public)")
        } catch {
            Config.log.error("Plan commit failed \(trace, privacy: .public)")
            throw error as? Problem ?? Config.failed
        }
    }
}

extension PlanStore {
    /// Compares both the local archive and the exact occurrence. A recurring
    /// OmniFocus task can keep its UUID while advancing to a different review.
    func applyCalendarMove(_ item: PlanItem, interval: DateInterval, version: UUID,
                           verifyBeforeCommit: () throws -> Void = {}) throws {
        try Task.checkCancellation()
        let move = try CalendarTaskMove(interval, for: item)
        try checkRevision(version)
        guard let index = items.firstIndex(where: { $0.id == item.id }), items[index] == item else {
            throw Config.stale
        }
        var updated = try move.applying(to: item, items: items, catalog: catalog, preferences: preferences)
        guard updated != item else { return }
        try schedule(&updated, previous: item.planned, reason: CalendarTaskMove.reason, at: Date())
        var next = items
        next[index] = updated
        try publish(snapshot(items: next), operation: .calendarMove) {
            try verifyBeforeCommit()
            guard !Task.isCancelled, move.zone == TimeZone.current else { throw Config.stale }
        }
    }
}

extension PlanStore {
    /// One local undo, valid only while both the plan generation and the calendar
    /// receipt revision still match the batch. Never sends a reverse remote write.
    struct SmartBatchUndo {
        fileprivate let originals: [UUID: PlanItem]
        fileprivate let receipts: CalendarSyncStore.Snapshot
        fileprivate let lags: GanttLagArchive.Snapshot
        fileprivate let zone: TimeZone
        let version: UUID
        let calendarRevision: UUID
        var count: Int { originals.count }
    }

    private enum BatchPolicy {
        static let reason = "批量智能排期"
        static let calendarChanged = Problem("日历同步记录已变更，未撤销本机排期。请在同步详情中核对。")
    }

    /// A fully recomputed preview is required. Only scheduling fields may differ
    /// from the exact occurrence in the store, even for OmniFocus and Markdown.
    func commitSmartBatch(_ plan: SmartBatchPlan, refreshed: SmartBatchPlan,
                          calendarRevision: UUID, now fixedTime: Date? = nil,
                          validateSource: () throws -> Void = {}) throws -> Int {
        let version = plan.request.version
        try checkRevision(version)
        let now = fixedTime ?? Date.now
        let updates = try plan.updates(refreshed: refreshed, now: now)
        guard !updates.isEmpty, updates.count <= SmartBatchRequest.maximumCount,
              updates.count <= items.count, plan.lags.version == version else { throw Config.stale }
        var originals = [UUID: PlanItem](), changed = [UUID: PlanItem]()
        for row in plan.rows where !row.slots.isEmpty {
            guard plan.request.selected.contains(row.id),
                  originals.updateValue(row.item, forKey: row.id) == nil else { throw Config.stale }
        }
        guard originals.count == updates.count else { throw Config.stale }
        for task in updates {
            guard let original = originals[task.id], original.isUnfinished,
                  original.schedulePinned != true,
                  task.planned != nil, task.plannedClock != nil,
                  changed.updateValue(task, forKey: task.id) == nil else { throw Config.stale }
            if let existing = original.scheduleParts {
                // An addition must preserve every prior reservation, including
                // its identity, pin, and the first part mirrored to Calendar.
                guard let remaining = plan.request.remaining[original.id],
                      let parts = task.scheduleParts, parts.first == existing.first,
                      parts.count > existing.count, existing.allSatisfy(parts.contains),
                      let row = plan.rows.first(where: { $0.id == original.id }) else { throw Config.stale }
                let added = try parts.filter { !existing.contains($0) }.map { try $0.interval() }
                let projection = try PlanRemainder(item: original, now: now)
                guard !projection.active, added == row.slots,
                      remaining > projection.futureMinutes,
                      row.minutes == remaining - projection.futureMinutes else { throw Config.stale }
            } else if plan.request.remaining[original.id] != nil {
                throw Config.stale
            }
            var allowed = original
            allowed.planned = task.planned
            allowed.plannedClock = task.plannedClock
            allowed.scheduleParts = task.scheduleParts
            guard allowed == task else { throw Config.stale }
            try task.validate()
        }
        var next = items
        for (index, current) in items.enumerated() {
            guard var task = changed.removeValue(forKey: current.id) else { continue }
            guard originals[current.id] == current else { throw Config.stale }
            try schedule(&task, previous: current.planned, reason: BatchPolicy.reason, at: now)
            next[index] = task
        }
        guard changed.isEmpty else { throw Config.stale }
        let limits = try GanttDateBounds.Index(timeBlocks: next, catalog: catalog)
        for id in originals.keys {
            guard let item = limits.items[id], let target = item.planned else { throw Config.stale }
            let bounds = try limits.resolve(item)
            try bounds.validateTimeBlock(for: item, day: target, clock: item.plannedClock)
            try bounds.validateParts(for: item)
        }
        try Task.checkCancellation()
        let calendar = CalendarSyncStore(home: home)
        func commit() throws {
            try publish(snapshot(items: next), operation: .save, checking: plan.lags) {
                guard plan.request.zone == .current else { throw Config.stale }
                if let receipts = plan.receipts { try calendar.check(receipts) }
                else if plan.usedCalendar { throw BatchPolicy.calendarChanged }
                // A different window can confirm a week without changing plans.json.
                try validateSource()
                try refreshed.checkCommitTime(at: fixedTime ?? Date.now)
            }
        }
        if plan.usedCalendar { try calendar.withExclusiveSync(commit) }
        else { try commit() }
        if let receipts = plan.receipts {
            smartBatchUndo = SmartBatchUndo(originals: originals, receipts: receipts, lags: plan.lags,
                                           zone: plan.request.zone, version: generation,
                                           calendarRevision: calendarRevision)
        } else {
            Config.log.notice("Local batch saved without undo because calendar receipts are unavailable")
        }
        Config.log.info("Saved smart batch, scheduled=\(updates.count, privacy: .public)")
        return updates.count
    }

    func dismissSmartBatchUndo(_ undo: SmartBatchUndo) {
        if smartBatchUndo?.version == undo.version { smartBatchUndo = nil }
    }

    func undoSmartBatch(_ undo: SmartBatchUndo, calendarRevision: UUID) throws {
        try checkRevision(undo.version)
        guard smartBatchUndo?.version == undo.version else { throw Config.stale }
        guard undo.calendarRevision == calendarRevision else { throw BatchPolicy.calendarChanged }
        var restored = items, before = undo.originals
        for (index, current) in items.enumerated() {
            guard let original = before.removeValue(forKey: current.id) else { continue }
            guard original.reviewIdentity == current.reviewIdentity else { throw Config.stale }
            restored[index] = original
        }
        guard before.isEmpty else { throw Config.stale }
        // Use the same lock order as calendar imports. The directory lock in
        // publish also covers independent edits to the dependency lag file.
        let calendar = CalendarSyncStore(home: home)
        try calendar.withExclusiveSync {
            try publish(snapshot(items: restored), operation: .save) {
                guard undo.zone == .current else { throw Config.stale }
                try calendar.check(undo.receipts)
                try GanttLagArchive(home: home).check(undo.lags)
            }
        }
        Config.log.info("Restored smart batch, count=\(undo.count, privacy: .public)")
    }
}

extension PlanStore {
    /// Outline items are always fresh, unscheduled local tasks. Validate the
    /// final forest, reserve capacity once and publish one ordinary plan swap.
    func saveGoalOutline(_ additions: [PlanItem], version: UUID, verify: () throws -> Void) throws {
        try checkRevision(version)
        guard !additions.isEmpty else { return }
        let capacity = try checkCreationCapacity(remote: false, additional: additions.count)
        let next = additions + items
        let forest = try LocalTaskTree(next)
        for task in additions {
            guard task.origin == .local, task.status == .todo, task.planned == nil,
                  task.original == nil, task.moves.isEmpty, task.scheduleParts == nil,
                  task.localRepeat == nil, task.workLog == nil, task.progressLog == nil
            else { throw PlanPolicy.invalid }
            try task.validate()
            if let parent = task.localParentID {
                guard let item = forest.records[parent], LocalTaskTree.canAddChild(to: item)
                else { throw LocalTaskTree.Rule.inactive }
            }
        }
        try publish(snapshot(items: next), operation: .save) {
            try capacity()
            try verify()
        }
    }
}
