import Foundation
import IsleCore
import OSLog

/// Never put reminder history in the interrupted "complete and wait" journal.
/// A damaged history must not prevent recovery of an in-flight external write.
struct FollowUpLedger: Sendable {
    enum Policy: LocalArchivePolicy {
        static let file = "follow-up-history.json"
        static let schema = 1
        static let maxBytes = 4 * IsleCore.Policy.mebibyte
        static let maxEvents = 64
        static let stale = Problem("等待状态或历史已变化，请刷新列表。")
        static let unavailable = Problem("本机跟进记录不可用。原记录已保留，请检查文件和可用空间。")
        static let full = Problem("跟进历史已达上限。请先清除不需要的历史。")
    }
    enum Change: Equatable, Sendable {
        case contacted, created, replied, resumed, interval(Int?), clear
    }
    struct Event: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case contacted, created, replied, resumed, interval
            var label: String {
                switch self {
                case .contacted: "已催办"
                case .created: "已创建催办任务"
                case .replied: "收到回复"
                case .resumed: "恢复跟进"
                case .interval: "修改周期"
                }
            }
        }
        let kind: Kind
        let date: Date
        let days: Int?
    }
    struct Log: Codable, Sendable {
        let key: FollowUpKey
        var events: [Event] = []
        func progress() throws -> FollowUpQueue.Progress {
            try key.validate()
            guard events.count <= Policy.maxEvents else { throw Policy.full }
            var result = FollowUpQueue.Progress()
            var prior: Date?
            for event in events {
                try PlanPolicy.validateDate(event.date)
                guard prior.map({ $0 <= event.date }) ?? true,
                      event.days.map({ event.kind == .interval && ActionRules.Limits.follow.contains($0) }) ?? true,
                      (event.kind == .resumed) == result.replied else { throw Policy.stale }
                switch event.kind {
                case .replied: result.replied = true
                case .interval: result.workdays = event.days
                case .created, .contacted, .resumed:
                    result.lastContact = event.date
                    result.replied = false
                }
                prior = event.date
            }
            return result
        }
    }
    private typealias File = LocalArchiveFile<Policy>
    private struct Archive: Codable {
        let schema: Int
        let logs: [Log]
    }
    private var baseline: Data?
    private var records = [FollowUpKey: Log]()
    private var states = [FollowUpKey: FollowUpQueue.Progress]()

    init(home: URL) throws {
        do {
            guard let data = try File(home: home).read() else { return }
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            guard archive.schema == Policy.schema, archive.logs.count <= PlanPolicy.maxRemote else { throw Policy.unavailable }
            for log in archive.logs {
                try Task.checkCancellation()
                let id = log.key
                guard !log.events.isEmpty, records[id] == nil else { throw Policy.unavailable }
                states[id] = try log.progress()
                records[id] = log
            }
            baseline = data
        } catch is CancellationError { throw CancellationError() }
        catch { throw Policy.unavailable }
    }

    func log(_ key: FollowUpKey) -> Log? {
        let record = records[key]
        return record?.key == key ? record : nil
    }
    func progress(_ key: FollowUpKey) -> FollowUpQueue.Progress {
        guard log(key) != nil else { return .init() }
        return states[key] ?? .init()
    }

    func checkRevision(home: URL) throws {
        guard try File(home: home).read() == baseline else { throw Policy.stale }
    }

    struct Pending: Sendable {
        fileprivate let data: Data
        fileprivate let baseline: Data?

        func publish(home: URL, check: () throws -> Void) throws {
            let file = try File(home: home)
            try file.exclusively {
                try check()
                try file.replaceLocked(data, replacing: baseline)
            }
            OmniWritePolicy.log.info("Saved local follow-up event")
        }
    }

    func write(_ change: Change, for key: FollowUpKey, at now: Date, home: URL,
               check: () throws -> Void) throws {
        try prepare(change, for: key, at: now).publish(home: home, check: check)
    }

    func prepare(_ change: Change, for key: FollowUpKey, at now: Date) throws -> Pending {
        try Task.checkCancellation()
        try key.validate()
        try PlanPolicy.validateDate(now)
        let id = key
        var next = records
        var record = log(key) ?? Log(key: key)
        let kind: Event.Kind?
        var days: Int?
        switch change {
        case .contacted: kind = .contacted
        case .created: kind = .created
        case .replied: kind = .replied
        case .resumed: kind = .resumed
        case .interval(let value): kind = .interval; days = value
        case .clear: kind = nil
        }
        if let kind {
            record.events.append(.init(kind: kind, date: now, days: days))
            _ = try record.progress()
            next[id] = record
        } else {
            guard log(key) != nil else { throw Policy.stale }
            next[id] = nil
        }
        guard next.count <= PlanPolicy.maxRemote else { throw Policy.full }
        let data = try JSONEncoder().encode(Archive(schema: Policy.schema, logs: Array(next.values)))
        guard data.count <= Policy.maxBytes else { throw Policy.full }
        try Task.checkCancellation()
        return Pending(data: data, baseline: baseline)
    }

    static func clear(home: URL, checking: () throws -> Void = {}) throws {
        let current = try Self(home: home)
        guard !current.records.isEmpty, let data = current.baseline else { return }
        let file = try File(home: home)
        let empty = try JSONEncoder().encode(Archive(schema: Policy.schema, logs: []))
        try file.exclusively {
            try checking()
            try file.replaceLocked(empty, replacing: data)
        }
    }
}
