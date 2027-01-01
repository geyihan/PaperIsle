import Foundation
import CryptoKit
import IsleCore

enum PlanPolicy {
    static let maxDepth = 32, maxTags = 64, maxTitle = Policy.PlanSource.maxTitle
    static let maxRemote = Policy.PlanSource.maxRemote, maxItems = 20_000, maxMoves = 100, maxReason = 256
    static let maxDependencies = PlanDependencyValidator.maxDependencies
    // Manual history stays bounded. Imported moves after that point each carry
    // the sync reason, so even this upper bound cannot fit in the archive.
    // The actual encoded byte limit is enforced for the whole commit.
    static func moveLimit(for origin: PlanOrigin) -> Int {
        guard origin == .omniFocus else { return maxMoves }
        return maxMoves + PlanArchivePolicy.maxBytes / PlanArchivePolicy.remoteMove.utf8.count
    }
    static let maxFacet = 256, maxNote = 4_096, maxPreferences = 512
    static let separator = " › "
    static let tagSeparator = CharacterSet(charactersIn: ",，")
    static let maxTagsText = (maxFacet + 1) * maxTags
    static let maxMarkdownLine = Policy.maxNote
    static let localPrefix = "local_"
    static let monday = 2
    static let weekDays = 7
    static let percent = 100
    static let maxGrid = weekDays * 6
    static let maxYear = 4000
    static let minYear = 1900
    static let calendar: Calendar = {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = .autoupdatingCurrent
        result.firstWeekday = monday
        return result
    }()
    static let earliest = calendar.date(from: DateComponents(year: minYear)) ?? .distantPast
    static let latest = calendar.date(from: DateComponents(year: maxYear, month: 12, day: 31)) ?? .distantFuture
    static let invalid = Problem("计划记录含有无效字段或来源信息。")
    static let unknown = "未归类"
    static let groupLabel = "计划中心"
    static let symbol = "calendar"
    static let key: Character = "y"
    static let help = "查看周计划、未排期和历史复盘 ⇧⌘Y"
    static let planSelection = "加入计划…"
    static let noQuote = "来源位置已变化，已打开文档。"
    static let singleLine = CharacterSet.controlCharacters.union(.newlines)
    static let multiline = CharacterSet.controlCharacters.subtracting(.init(charactersIn: "\t\r\n"))
    static func validateDate(_ date: Date?) throws {
        guard let date else { return }
        guard date.timeIntervalSinceReferenceDate.isFinite, (earliest...latest).contains(date) else {
            throw Problem("计划日期超出可用范围。")
        }
    }

    static func checkInput(_ value: String, _ field: String, limit: Int) throws {
        guard value.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size,
              value.count <= limit, value.rangeOfCharacter(from: singleLine) == nil else {
            throw Problem("\(field)须为单行文字，最多 \(limit) 字。")
        }
    }

    static func check(_ value: String, _ field: String, limit: Int, lines: Bool = false, empty: Bool = false) throws {
        guard value.utf8.count <= limit * MemoryLayout<Unicode.Scalar>.size,
              value.count <= limit, empty || !value.clean.isEmpty,
              lines || value == value.clean,
              value.rangeOfCharacter(from: lines ? multiline : singleLine) == nil else {
            throw Problem("\(field)格式无效，最多 \(limit) 字。")
        }
    }
}

/// Both local schedulers supply a validated civil day at midnight. Remote
/// writeback additionally checks the exact time it will send to OmniFocus.
enum PlanDeadline {
    static let exceeded = Problem("新计划日不能晚于截止日。截止时间保持不变。")

    /// Local and Markdown dates at the start of a civil day include the whole day.
    /// The same timestamp from OmniFocus still represents an exact deadline.
    static func isDateOnly(_ item: PlanItem, calendar: Calendar = PlanPolicy.calendar) -> Bool {
        guard item.origin != .omniFocus, let due = item.due,
              due.timeIntervalSinceReferenceDate.isFinite else { return false }
        return due == calendar.startOfDay(for: due)
    }

    static func hasPassed(_ item: PlanItem, at instant: Date, calendar: Calendar = PlanPolicy.calendar) -> Bool {
        guard let due = item.due, due.timeIntervalSinceReferenceDate.isFinite,
              instant.timeIntervalSinceReferenceDate.isFinite, instant > due else { return false }
        return !isDateOnly(item, calendar: calendar) || !calendar.isDate(instant, inSameDayAs: due)
    }

    static func conflicts(day: Date, due: Date?) -> Bool {
        guard let due else { return false }
        return day > due
    }
}

enum PlanScope: String, CaseIterable, Identifiable, Sendable {
    case day = "日", week = "周", month = "月", unscheduled = "未排期", review = "复盘"
    var id: Self { self }
}

enum PlanGroup: String, Codable, CaseIterable, Identifiable, Sendable {
    case tag, project, library
    var id: Self { self }
    var label: String {
        switch self {
        case .tag: "标签"
        case .project: "项目"
        case .library: "知识库"
        }
    }
    var unassigned: String {
        switch self {
        case .tag: "无标签"
        case .project: "无项目"
        case .library: "未关联知识库"
        }
    }
    var unavailable: String { "已选\(label)（暂无匹配）" }
}

enum PlanOrigin: String, Codable, CaseIterable, Identifiable, Sendable {
    case local, markdown, omniFocus
    var id: Self { self }
    var label: String {
        switch self {
        case .local: "纸屿本地"
        case .markdown: "Markdown 待办"
        case .omniFocus: "OmniFocus"
        }
    }
}

enum PlanStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case todo, doing, done, cancelled
    var id: Self { self }
    /// Cancelled records stay available for review and recovery. Visibility
    /// should never change whether a record contributes to workload.
    var countsAsWork: Bool { self != .cancelled }
    var label: String {
        switch self {
        case .todo: "未开始"
        case .doing: "进行中"
        case .done: "已完成"
        case .cancelled: "已取消"
        }
    }
}

struct PlanFacet: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let path: [String]
    var name: String { path.last ?? PlanPolicy.unknown }
    var fullName: String { path.joined(separator: PlanPolicy.separator) }

    static func local(_ name: String) throws -> Self {
        try PlanPolicy.check(name, "分类名称", limit: PlanPolicy.maxFacet)
        let digest = SHA256.hash(data: Data(Organization.key(name).utf8))
        return Self(id: PlanPolicy.localPrefix + digest.map { String(format: "%02x", $0) }.joined(), path: [name])
    }

    func validate() throws {
        guard TaskLinkPolicy.validID(id), !path.isEmpty, path.count <= PlanPolicy.maxDepth else { throw PlanPolicy.invalid }
        for part in path { try PlanPolicy.check(part, "项目或标签", limit: PlanPolicy.maxFacet) }
    }
}

/// Built once per imported directory. Menus and commits both use the same
/// membership test, including inherited historical status.
struct ProjectHeadingDirectory {
    private let projects: Set<String>
    private let tasks: Set<String>

    init(catalog: OmniCatalog?) {
        let access = OmniCompletionAccess(enabled: true, catalog: catalog)
        projects = Set((catalog?.projects ?? []).compactMap {
            $0.status == .done || $0.status == .dropped ? nil : $0.id
        })
        tasks = Set((catalog?.taskIDs ?? []).filter { !access.isHistorical($0) })
    }

    func permits(_ item: PlanItem, omniEnabled: Bool) -> Bool {
        guard !item.missing, item.status.countsAsWork, let project = item.project else { return false }
        if item.origin != .omniFocus { return true }
        guard omniEnabled, let remoteID = item.remoteID else { return false }
        return projects.contains(project.id) && tasks.contains(remoteID)
    }

    func permitsProject(_ id: String, omniEnabled: Bool) -> Bool {
        omniEnabled && projects.contains(id)
    }
}

extension ProjectHeadings {
    /// Include temporarily missing items and empty directory projects. Only
    /// archive changes call this, never the filtered set from a planner view.
    func retainingTasks(_ items: [PlanItem], catalog: OmniCatalog?, previous: [PlanItem] = []) throws -> Self? {
        var projects = Set(items.compactMap { $0.project?.id })
        if let catalog {
            projects.formUnion(catalog.projects.lazy.map(\.id))
            // An empty imported project can disappear temporarily, even with a local-looking ID.
            // Only a local edit that removed the last task proves a generated project is gone.
            var absent = Set(headings.lazy.map(\.projectID)).subtracting(projects)
            for item in previous {
                if absent.isEmpty { break }
                guard item.origin != .omniFocus, let project = item.project, absent.contains(project.id),
                      project.id.hasPrefix(PlanPolicy.localPrefix), (try? PlanFacet.local(project.name)) == project
                else { continue }
                absent.remove(project.id)
            }
            projects.formUnion(absent)
        }
        return try retaining(items, projects: projects)
    }
}

struct PlanPreferences: Codable, Equatable, Sendable {
    var group: PlanGroup = .tag
    var pinned: [String] = []
    var hidden: Set<String> = []
    var collapsed: Set<String> = []
    var hideEmpty = true
    // Optional so archives saved before folder filtering decode unchanged.
    var savedCustomers: [OmniSavedCustomer]?
    // Absent in legacy archives and when there are no work restrictions.
    var workRules: PlanWorkScope?
    var capacitySettings: PlanCapacitySettings? = nil
    var weeklyFocus: [String: [UUID]]? = nil
    // Recurring local targets in minutes, keyed by stable project ID. No titles or task contents.
    var weeklyProjectGoals: [String: Int]? = nil
    // Local organization only. Task text, parent links and source files are unchanged.
    var projectHeadings: ProjectHeadings? = nil
    var collapseDaySummary: Bool? = nil
    // IDs only. A missing preference leaves every existing task untouched.
    var quadrantConfig: PlanQuadrantConfig? = nil
    // Local task tags have no separate directory. Retain bound names when the last task leaves.
    var quadrantLocalTags: [PlanFacet]? = nil
    var workScope: PlanWorkScope {
        get { workRules ?? .init() }
        set { workRules = newValue.active ? newValue : nil }
    }
    var effectiveCapacity: PlanCapacitySettings { capacitySettings ?? .init() }
    func retainingFocus(in items: [PlanItem]) -> Self {
        guard let weeklyFocus else { return self }
        let active = Set(items.lazy.filter { !$0.missing && $0.status.countsAsWork }.map(\.id))
        let map = weeklyFocus.compactMapValues { ids -> [UUID]? in
            let valid = ids.filter(active.contains)
            return valid.isEmpty ? nil : valid
        }
        var result = self
        result.weeklyFocus = map.isEmpty ? nil : map
        return result
    }

    var hasScheduledSettings: Bool {
        capacitySettings != nil || weeklyFocus != nil || collapseDaySummary != nil
    }

    func validate() throws {
        try OmniSavedCustomer.validate(savedCustomers ?? [])
        try workRules?.validate()
        try capacitySettings?.validate()
        try ProjectWeeklyGoals.validate(weeklyProjectGoals)
        try projectHeadings?.validate()
        try quadrantConfig?.validate()
        if let quadrantLocalTags {
            guard let quadrantConfig, quadrantLocalTags.count <= PlanQuadrant.allCases.count,
                  Set(quadrantLocalTags.map(\.id)).count == quadrantLocalTags.count else { throw PlanPolicy.invalid }
            for tag in quadrantLocalTags {
                guard quadrantConfig.tagIDs.values.contains(tag.id), try PlanFacet.local(tag.name) == tag
                else { throw PlanPolicy.invalid }
            }
        }
        if let weeklyFocus {
            guard weeklyFocus.count <= WeekPolicy.maxWeeks else { throw PlanPolicy.invalid }
            for (key, ids) in weeklyFocus {
                _ = try WeekPolicy.decode(key)
                guard !ids.isEmpty, ids.count <= PlanCapacitySettings.maxWeeklyFocus,
                      Set(ids).count == ids.count else { throw PlanPolicy.invalid }
            }
        }
        let error = Problem("标签显示设置无效或超过 \(PlanPolicy.maxPreferences) 项。")
        guard max(pinned.count, hidden.count, collapsed.count) <= PlanPolicy.maxPreferences,
              Set(pinned).count == pinned.count, hidden.isDisjoint(with: pinned),
              pinned.allSatisfy(TaskLinkPolicy.validID), hidden.allSatisfy(TaskLinkPolicy.validID),
              collapsed.allSatisfy(TaskLinkPolicy.validID) else { throw error }
    }
}

struct PlanMarkdown: Codable, Hashable, Sendable {
    let line: Int
    let text: String
    let heading: String?
    var modified: Date? = nil
    var unique = false
}

struct PlanMove: Codable, Hashable, Sendable {
    let from: Date?
    let to: Date?
    let reason: String
    let at: Date
}

struct PlanItem: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    // The active OmniFocus task keeps its ID, links and notes when it advances.
    // Weekly reviews follow the occurrence that owned the schedule instead.
    var reviewID: UUID?
    var reviewIdentity: UUID { reviewID ?? id }
    var title: String
    var origin: PlanOrigin = .local
    var status: PlanStatus = .todo
    var planned: Date?
    var original: Date?
    var completed: Date?
    var due: Date?
    var extra = false
    var key: EntryKey?
    var libraryName: String?
    var project: PlanFacet?
    var tags: [PlanFacet] = []
    var remoteID: String?
    var missing = false
    var remotePlan: Date?
    var anchor: Clipping?
    var markdown: PlanMarkdown?
    var note = ""
    var moves: [PlanMove] = []
    var localParentID: UUID?
    var plannedClock: PlanClock? = nil
    var estimatedMinutes: Int? = nil
    var durationDays: Int? = nil
    var actualMinutes: Int? = nil
    var milestone: Bool? = nil
    var materials: [TaskMaterial]? = nil
    var scheduleParts: [PlanSchedulePart]? = nil
    var workLog: PlanWorkLog? = nil
    var progressLog: PlanProgressLog? = nil
    var schedulePinned: Bool? = nil

    var hasSchedulePin: Bool {
        schedulePinned == true || scheduleParts?.contains { $0.schedulePinned == true } == true
    }

    var lastScheduledDay: Date? { scheduleParts?.last?.day ?? planned }
    var completionTarget: Date? { scheduleParts?.last?.day ?? original ?? planned }

    var hasSessionFields: Bool { scheduleParts != nil || workLog != nil }

    var hasScheduledFields: Bool {
        plannedClock != nil || estimatedMinutes != nil || durationDays != nil ||
            actualMinutes != nil || milestone == true || hasSessionFields
    }

    func validate() throws {
        typealias P = PlanPolicy
        try validateMaterials()
        try validateStoredParts()
        try validateWorkLog()
        try progressLog?.validate(workLog: workLog, item: self)
        // A split task owns pins on individual reservations only. Keeping one
        // representation prevents a hidden whole-task pin after editing parts.
        if schedulePinned == true {
            guard planned != nil, scheduleParts == nil else { throw P.invalid }
        }
        try P.check(title, "任务名", limit: P.maxTitle)
        try P.check(note, "计划备注", limit: P.maxNote, lines: true, empty: true)
        for date in [planned, original, completed, due, remotePlan] { try P.validateDate(date) }
        if let plannedClock {
            guard planned != nil else { throw P.invalid }
            try plannedClock.validate()
        }
        if let estimatedMinutes {
            guard PlanCapacitySettings.estimatedRange.contains(estimatedMinutes) else { throw P.invalid }
        }
        if let durationDays {
            guard PlanCapacitySettings.durationDaysRange.contains(durationDays) else { throw P.invalid }
        }
        if let actualMinutes {
            guard PlanCapacitySettings.actualMinutesRange.contains(actualMinutes) else { throw P.invalid }
        }
        if milestone == true {
            guard durationDays == nil else { throw P.invalid }
        }
        guard moves.count <= P.moveLimit(for: origin), tags.count <= P.maxTags,
              Set(tags.map(\.id)).count == tags.count,
              status == .done || completed == nil,
              origin == .omniFocus || (remoteID == nil && !missing && remotePlan == nil && reviewID == nil),
              localParentID == nil || (origin == .local && localParentID != id),
              origin == .markdown || markdown == nil else { throw P.invalid }
        try project?.validate()
        for tag in tags { try tag.validate() }
        for (index, move) in moves.enumerated() {
            guard index < P.maxMoves || move.reason == PlanArchivePolicy.remoteMove else { throw P.invalid }
            try P.check(move.reason, "改期原因", limit: P.maxReason)
            try P.validateDate(move.from)
            try P.validateDate(move.to)
            try P.validateDate(move.at)
        }
        if let name = libraryName {
            guard key != nil else { throw P.invalid }
            try P.check(name, "知识库", limit: ClippingPolicy.maxLibraryName)
        }
        if let anchor {
            try anchor.validate()
            guard anchor.key == key else { throw P.invalid }
        }
        switch origin {
        case .omniFocus:
            guard let remoteID, TaskLinkPolicy.validID(remoteID) else { throw P.invalid }
        case .markdown:
            guard let markdown, key != nil, anchor == nil, (1...P.maxMarkdownLine).contains(markdown.line) else {
                throw P.invalid
            }
            try P.validateDate(markdown.modified)
            try P.check(markdown.text, "待办原文", limit: P.maxMarkdownLine, lines: true)
            if let heading = markdown.heading { try P.check(heading, "待办标题", limit: P.maxMarkdownLine, lines: true) }
        case .local:
            guard status != .done || completed != nil else { throw P.invalid }
        }
    }
}

struct OmniPlanRecord: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let project: PlanFacet?
    let tags: [PlanFacet]
    let planned: Date?
    let due: Date?
    let completed: Date?
    let status: TaskLinkStatus

    func validate() throws {
        guard status != .missing, status == .completed || completed == nil else { throw PlanPolicy.invalid }
        let snapshot = PlanItem(title: title, origin: .omniFocus, status: status == .completed ? .done : .todo,
                                planned: planned, completed: completed, due: due,
                                project: project, tags: tags, remoteID: id)
        try snapshot.validate()
    }
}
