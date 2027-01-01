import Foundation
import IsleCore

/// Local wall-clock time (00:00–23:59) without an embedded time zone.
/// Combined with a civil day (`PlanItem.planned`) to avoid drift across travel.
struct PlanClock: Codable, Hashable, Comparable, Sendable {
    static let minutesPerHour = 60
    static let maxHour = 23
    static let maxMinute = 59
    static let minutesPerDay = 24 * minutesPerHour

    let hour: Int
    let minute: Int

    var totalMinutes: Int { hour * Self.minutesPerHour + minute }

    var label: String {
        String(format: "%02d:%02d", hour, minute)
    }

    init(hour: Int, minute: Int) {
        self.hour = hour
        self.minute = minute
    }

    init?(date: Date, in zone: TimeZone = .current) {
        guard (try? PlanPolicy.validateDate(date)) != nil else { return nil }
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour, let minute = components.minute,
              (0...Self.maxHour).contains(hour), (0...Self.maxMinute).contains(minute) else { return nil }
        self.hour = hour
        self.minute = minute
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.totalMinutes < rhs.totalMinutes
    }

    func validate() throws {
        guard (0...Self.maxHour).contains(hour), (0...Self.maxMinute).contains(minute) else {
            throw PlanPolicy.invalid
        }
    }

    /// Resolve a unique instant on the given civil day in `zone`.
    /// Returns `nil` when hitting a DST gap or ambiguous repeated-hour fold.
    func exactDate(on day: Date, in zone: TimeZone = .current) -> Date? {
        guard (try? validate()) != nil, (try? PlanPolicy.validateDate(day)) != nil else { return nil }
        var calendar = PlanPolicy.calendar
        calendar.timeZone = zone
        guard let first = calendar.date(bySettingHour: hour, minute: minute, second: .zero, of: day,
                                        matchingPolicy: .strict, repeatedTimePolicy: .first),
              calendar.isDate(first, inSameDayAs: day),
              first == calendar.date(bySettingHour: hour, minute: minute, second: .zero, of: day,
                                     matchingPolicy: .strict, repeatedTimePolicy: .last),
              (try? PlanPolicy.validateDate(first)) != nil else { return nil }
        return first
    }
}

struct PlanCapacitySettings: Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable, Identifiable, Sendable {
        case hours = "按小时"
        case count = "按项数"
        var id: Self { self }
    }

    static let workMinutesRange = 60...PlanClock.minutesPerDay
    static let defaultWorkMinutes = 360
    static let defaultBlock = 30
    static let blockChoices = [15, 30, 45, 60, 90, 120]
    static let estimatedRange = Policy.PlanSource.estimatedMinutes
    static let durationDaysRange = 1...365
    static let actualMinutesRange = 1...60_000
    static let maxWeeklyFocus = 3
    static let invalid = Problem("每日容量或可用时段设置无效。")

    var mode: Mode = .hours
    var dailyCountLimit: Int = WorkloadPolicy.defaultCapacity
    var dailyWorkMinutes: Int = defaultWorkMinutes
    var workdayStart: PlanClock = .init(hour: 9, minute: 0)
    var workdayEnd: PlanClock = .init(hour: 18, minute: 0)
    var defaultBlockMinutes: Int = defaultBlock
    var includeUnavailableInWorkload = false
    var milestoneTagID: String? = nil
    /// nil preserves legacy all-day accounting. An empty map explicitly uses
    /// the default interval for the whole week. An empty day is unavailable.
    var availabilityWindows: [Int: [PlanAvailabilityWindow]]? = nil

    func validate() throws {
        guard WorkloadPolicy.capacityRange.contains(dailyCountLimit),
              Self.workMinutesRange.contains(dailyWorkMinutes),
              Self.blockChoices.contains(defaultBlockMinutes) else { throw Self.invalid }
        do {
            try workdayStart.validate()
            try workdayEnd.validate()
        } catch {
            throw Self.invalid
        }
        guard workdayEnd > workdayStart else { throw Self.invalid }
        try validateAvailability()
        if let milestoneTagID, !TaskLinkPolicy.validID(milestoneTagID) { throw Self.invalid }
    }
}

enum PlanAvailability: Equatable, Sendable {
    case available
    case deferred(until: Date?)
    case blocked
    case onHold

    var isAvailable: Bool { self == .available }

    var symbol: String? {
        switch self {
        case .available: nil
        case .deferred: "hourglass"
        case .blocked: "link"
        case .onHold: "pause.circle"
        }
    }

    func badge(calendar: Calendar = PlanPolicy.calendar) -> String? {
        switch self {
        case .available:
            return nil
        case .deferred(let date):
            guard let date else { return "已推迟" }
            let month = calendar.component(.month, from: date)
            let day = calendar.component(.day, from: date)
            return "推迟至 \(month)/\(day)"
        case .blocked:
            return "等待前置"
        case .onHold:
            return "项目已暂停"
        }
    }
}

enum PlanTimeModel {
    static let minutesPerHour = PlanClock.minutesPerHour

    /// Local/explicit value takes precedence; OmniFocus tasks fall back to synced TaskMeta.
    /// Unestimated tasks remain `nil` rather than guessing a synthetic duration.
    static func effectiveEstimatedMinutes(for item: PlanItem, catalog: OmniCatalog?) -> Int? {
        if let local = item.estimatedMinutes { return local }
        if item.origin == .omniFocus, let id = item.remoteID {
            return catalog?.taskMeta?[id]?.estimatedMinutes
        }
        return nil
    }

    static func isFlagged(_ item: PlanItem, catalog: OmniCatalog?) -> Bool {
        guard item.origin == .omniFocus, let id = item.remoteID else { return false }
        return catalog?.taskMeta?[id]?.flagged == true
    }

    static func deferDate(for item: PlanItem, catalog: OmniCatalog?) -> Date? {
        guard item.origin == .omniFocus, let id = item.remoteID else { return nil }
        return catalog?.taskMeta?[id]?.deferDate
    }

    static func availability(
        for item: PlanItem,
        referenceDay: Date,
        catalog: OmniCatalog?,
        dependencies: [PlanDependency] = [],
        itemsByID: [UUID: PlanItem] = [:],
        calendar: Calendar = PlanPolicy.calendar
    ) -> PlanAvailability {
        let projectStatuses: [String: OmniCatalog.ProjectStatus]
        if let catalog {
            var map = [String: OmniCatalog.ProjectStatus]()
            for project in catalog.projects {
                if let status = project.status { map[project.id] = status }
            }
            projectStatuses = map
        } else {
            projectStatuses = [:]
        }
        var openPredecessors = Set<UUID>()
        for dep in dependencies where dep.successorID == item.id {
            if let pred = itemsByID[dep.predecessorID], !pred.missing,
               pred.status == .todo || pred.status == .doing {
                openPredecessors.insert(dep.successorID)
                break
            }
        }
        return availability(for: item, referenceDay: referenceDay, catalog: catalog,
                            projectStatuses: projectStatuses, blockedByDependency: openPredecessors,
                            calendar: calendar)
    }

    static func availability(
        for item: PlanItem,
        referenceDay: Date,
        catalog: OmniCatalog?,
        projectStatuses: [String: OmniCatalog.ProjectStatus],
        blockedByDependency: Set<UUID>,
        calendar: Calendar = PlanPolicy.calendar
    ) -> PlanAvailability {
        let dayEnd = calendar.dateInterval(of: .day, for: referenceDay)?.end ?? referenceDay
        if item.origin == .omniFocus {
            if let projectID = item.project?.id, projectStatuses[projectID] == .onHold {
                return .onHold
            }
            if let remoteID = item.remoteID, let meta = catalog?.taskMeta?[remoteID] {
                if let deferDate = meta.deferDate,
                   deferDate >= dayEnd || (meta.availability == .blocked && deferDate > referenceDay) {
                    return .deferred(until: deferDate)
                }
                if meta.availability == .blocked {
                    return .blocked
                }
            }
        }
        if blockedByDependency.contains(item.id) {
            return .blocked
        }
        return .available
    }

    static func blockedSuccessors(dependencies: [PlanDependency], items: [PlanItem]) -> Set<UUID> {
        guard !dependencies.isEmpty else { return [] }
        // The dependency engine needs IDs, never copies of the entire plan archive.
        var remaining = Set(dependencies.map(\.predecessorID))
        var active = Set<UUID>()
        for item in items where !item.missing && (item.status == .todo || item.status == .doing) {
            if remaining.remove(item.id) != nil { active.insert(item.id) }
            if remaining.isEmpty { break }
        }
        var blocked = Set<UUID>()
        for edge in dependencies where active.contains(edge.predecessorID) {
            blocked.insert(edge.successorID)
        }
        return blocked
    }

    static func projectStatusMap(catalog: OmniCatalog?) -> [String: OmniCatalog.ProjectStatus] {
        guard let catalog else { return [:] }
        var map = [String: OmniCatalog.ProjectStatus]()
        for project in catalog.projects {
            if let status = project.status { map[project.id] = status }
        }
        return map
    }

    static func formatMinutes(_ minutes: Int) -> String {
        guard minutes > .zero else { return "0m" }
        if minutes < minutesPerHour { return "\(minutes)m" }
        let hours = minutes / minutesPerHour
        let rem = minutes % minutesPerHour
        if rem == .zero { return "\(hours)h" }
        if rem == minutesPerHour / 2 { return "\(hours).5h" }
        return "\(hours)h\(rem)m"
    }

    static func formatHours(_ minutes: Int) -> String {
        guard minutes > .zero else { return "0h" }
        if minutes % minutesPerHour == .zero { return "\(minutes / minutesPerHour)h" }
        if minutes % (minutesPerHour / 2) == .zero { return "\(minutes / minutesPerHour).5h" }
        return String(format: "%.1fh", Double(minutes) / Double(minutesPerHour))
    }
}

/// Scoped to exactly one archive generation. Shared by capacity, layout and the backlog.
struct PlanTimeIndex: Sendable {
    let statuses: [String: OmniCatalog.ProjectStatus]
    let blocked: Set<UUID>

    init(items: [PlanItem], catalog: OmniCatalog?, dependencies: [PlanDependency]) {
        statuses = PlanTimeModel.projectStatusMap(catalog: catalog)
        blocked = PlanTimeModel.blockedSuccessors(dependencies: dependencies, items: items)
    }
}
