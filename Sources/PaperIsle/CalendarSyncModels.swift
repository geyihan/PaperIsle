import Foundation
import IsleCore
import OSLog

enum CalendarSyncPolicy {
    static let batchLimit = 128
    static let schema = 1
    static let delay: Duration = .milliseconds(650)
    static let busyTitle = "忙碌"
    static let completionPrefix = "已完成 · "
    static let linkHost = "calendar-task"
    static let maxTitle = PlanPolicy.maxTitle + completionPrefix.count
    static let unavailable = Problem("日历同步已暂停。请核对读取权限、任务来源和写入规则。")
    static let invalid = Problem("日历关联或项目映射无效，已停止写入。")
    static let changed = Problem("计划、日程或设置已变化，请刷新后重新核对。")
    static let destination = Problem("目标日历不可写或已移除，请重新选择。")
    static let log = Logger(subsystem: Policy.subsystem, category: "calendar-sync")
    static let manage = "日历同步…"
    static let export = "同步到 Apple 日历…"
    static let icon = "calendar.badge.clock"
    static let partsHint = "启用日历写入后，仅首段与 Apple 日历同步，其余时段保留在计划中心。"

    private static let digestLength = LibraryFormat.sha(Data()).utf8.count
    static func digest(_ value: String) -> Bool {
        value.utf8.count == digestLength &&
        value.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    static func check(_ interval: DateInterval) throws {
        try PlanPolicy.validateDate(interval.start)
        try PlanPolicy.validateDate(interval.end)
        guard interval.duration > .zero, interval.duration <= TimeInterval(PlanClock.minutesPerDay) * GanttSlotPlan.secondsPerMinute
        else { throw invalid }
    }
}

enum CalendarSyncError: Error { case beforeWrite, ambiguous, stale }

/// The URL holds a random association nonce. It contains no task name, database ID,
/// customer name or credentials, and never grants permission to write.
enum CalendarEventMarker {
    static func url(_ token: UUID) -> URL {
        URL(string: Policy.linkScheme + "://" + CalendarSyncPolicy.linkHost + "/" + token.uuidString)!
    }

    static func token(_ url: URL?) -> UUID? {
        guard let url, url.baseURL == nil,
              url.absoluteString.utf8.count <= MeetingPolicy.identifierLimit,
              let token = UUID(uuidString: url.lastPathComponent),
              url.absoluteString == self.url(token).absoluteString else { return nil }
        return token
    }
}

struct CalendarSyncConfig: Codable, Equatable, Sendable {
    var enabled = false
    var automatic = false
    var includeTitles = false
    var origins: Set<PlanOrigin> = [.local]
    var defaultCalendarID: String?
    var mappings = [String: String]()

    func validate() throws {
        guard !enabled || (!origins.isEmpty && (defaultCalendarID != nil || !mappings.isEmpty)),
              mappings.count <= PlanPolicy.maxItems,
              defaultCalendarID.map(CalendarBusyFeed.Settings.valid) ?? true,
              mappings.allSatisfy({ CalendarSyncPolicy.digest($0.key) && CalendarBusyFeed.Settings.valid($0.value) })
        else { throw CalendarSyncPolicy.invalid }
    }
}

struct CalendarEventDraft: Equatable, Sendable {
    let token: UUID
    let calendarID: String
    let interval: DateInterval
    let title: String
    var retainedTitleHash: String?
    var localTitleHash: String { LibraryFormat.sha(Data(title.utf8)) }
    var titleHash: String { retainedTitleHash ?? localTitleHash }

    func validate() throws {
        guard CalendarBusyFeed.Settings.valid(calendarID),
              retainedTitleHash.map(CalendarSyncPolicy.digest) ?? true else { throw CalendarSyncPolicy.invalid }
        try PlanPolicy.check(title, "日历标题", limit: CalendarSyncPolicy.maxTitle)
        try CalendarSyncPolicy.check(interval)
    }

    func matches(_ record: CalendarEventRecord) -> Bool {
        token == record.token && calendarID == record.calendarID && interval == record.interval && titleHash == record.titleHash
    }
}

struct CalendarEventRecord: Codable, Equatable, Sendable {
    let token: UUID
    let eventID: String
    let calendarID: String
    let interval: DateInterval
    let titleHash: String
    func validate() throws {
        guard CalendarBusyFeed.Settings.valid(eventID), CalendarBusyFeed.Settings.valid(calendarID),
              CalendarSyncPolicy.digest(titleHash) else { throw CalendarSyncPolicy.invalid }
        try CalendarSyncPolicy.check(interval)
    }
}

protocol CalendarEventTransport: Sendable {
    func lookup(_ record: CalendarEventRecord) throws -> CalendarEventRecord?
    func recover(token: UUID, calendarID: String, interval: DateInterval, titleHash: String) throws -> CalendarEventRecord?
    func save(_ draft: CalendarEventDraft, replacing expected: CalendarEventRecord?,
              authorize: () throws -> Void) throws -> CalendarEventRecord
    func remove(_ expected: CalendarEventRecord, authorize: () throws -> Void) throws
    func createCalendar(name: String, accountID: String, authorize: () throws -> Void) throws -> String
}

struct CalendarSyncLink: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case pending, linked, detached }
    let taskID: UUID
    let occurrence: UUID
    let origin: PlanOrigin
    let token: UUID
    var calendarID: String
    var interval: DateInterval
    var titleHash: String
    var eventID: String?
    var acceptedLocalTitle: String?
    var movingFrom: CalendarEventRecord?
    let sourceHash: String?

    static func sourceHash(_ item: PlanItem) -> String? {
        item.remoteID.map { LibraryFormat.sha(Data($0.utf8)) }
    }
    var status: Status

    init(item: PlanItem, draft: CalendarEventDraft) {
        taskID = item.id
        sourceHash = Self.sourceHash(item)
        occurrence = item.reviewIdentity
        origin = item.origin
        token = draft.token
        calendarID = draft.calendarID
        interval = draft.interval
        titleHash = draft.titleHash
        status = .pending
    }

    var record: CalendarEventRecord? {
        guard let eventID else { return nil }
        return .init(token: token, eventID: eventID, calendarID: calendarID, interval: interval, titleHash: titleHash)
    }

    mutating func adopt(_ event: CalendarEventRecord) throws {
        try event.validate()
        guard event.token == token else { throw CalendarSyncPolicy.invalid }
        movingFrom = nil
        acceptedLocalTitle = nil
        eventID = event.eventID
        calendarID = event.calendarID
        titleHash = event.titleHash
        interval = event.interval
        status = .linked
    }
}

struct CalendarSyncArchive: Codable, Equatable, Sendable {
    var schema = CalendarSyncPolicy.schema
    var config = CalendarSyncConfig()
    var grant: UUID?
    var links = [UUID: CalendarSyncLink]()

    func validate() throws {
        try config.validate()
        guard schema == CalendarSyncPolicy.schema, links.count <= PlanPolicy.maxItems else { throw CalendarSyncPolicy.invalid }
        var tokens = Set<UUID>(), events = Set<String>()
        for (key, link) in links {
            guard key == link.occurrence, tokens.insert(link.token).inserted,
                  link.sourceHash.map(CalendarSyncPolicy.digest) ?? (link.origin != .omniFocus),
                  link.acceptedLocalTitle.map(CalendarSyncPolicy.digest) ?? true,
                  CalendarBusyFeed.Settings.valid(link.calendarID), CalendarSyncPolicy.digest(link.titleHash)
            else { throw CalendarSyncPolicy.invalid }
            try CalendarSyncPolicy.check(link.interval)
            if let from = link.movingFrom {
                try from.validate()
                guard link.status == .pending, from.token == link.token, from.calendarID != link.calendarID,
                      events.insert(from.eventID).inserted else { throw CalendarSyncPolicy.invalid }
            }
            if let record = link.record {
                try record.validate()
                guard link.status != .pending, events.insert(record.eventID).inserted else { throw CalendarSyncPolicy.invalid }
            } else if link.status == .linked { throw CalendarSyncPolicy.invalid }
        }
    }
}

enum CalendarSyncAction: Sendable { case useCalendar, useTask, detach, recreate, remove, relink }

struct CalendarSyncRow: Identifiable, Equatable, Sendable {
    enum State: String, Sendable {
        case create = "待写入", update = "待更新日历", receive = "待接收改期", conflict = "两边有改动"
        case current = "已同步", detached = "已解除", pending = "写入待核对", unavailable = "暂不可用"
        case restored = "原任务已有日程，需核对"
        case unscheduled = "已取消排期", unmapped = "未指定日历", invalid = "时间不支持"
    }
    let id: UUID
    let taskID: UUID
    let title: String
    let origin: PlanOrigin
    let project: String?
    let calendarID: String?
    let local: DateInterval?
    let remote: DateInterval?
    var state: State
    var canUseCalendar = true
    var canRecreate = true
    var remoteCalendarID: String? = nil
    var firstPartOnly = false
    // Completion and remapping can also prevent an import without invalidating the first slot.
    var invalidFirstPart = false
    var receiveReview: CalendarReceiveReview?
    /// Verified local occupancy, including any seconds restored by a synced clock.
    /// The original minute-level calendar event remains in remote and in its receipt.
    var receiveReservation: DateInterval?
}
