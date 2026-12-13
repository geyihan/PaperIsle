import Foundation
import IsleCore

/// The subset of OmniFocus recurrence rules the editor can reproduce losslessly.
/// Keep the UI fields typed; only the automation and archive use the ICS string.
struct OmniRepeatRule: Equatable, Sendable, Codable {
    enum Frequency: String, CaseIterable, Codable, Sendable, Identifiable {
        case daily = "DAILY", weekly = "WEEKLY", monthly = "MONTHLY", yearly = "YEARLY"
        var id: Self { self }
        var label: String {
            switch self {
            case .daily: "天"
            case .weekly: "周"
            case .monthly: "月"
            case .yearly: "年"
            }
        }
    }

    enum Schedule: String, CaseIterable, Codable, Sendable, Identifiable {
        case regular, afterCompletion
        var id: Self { self }
        var label: String {
            switch self {
            case .regular: "固定周期"
            case .afterCompletion: "完成后"
            }
        }
    }

    enum Anchor: String, CaseIterable, Codable, Sendable, Identifiable {
        case planned, due
        var id: Self { self }
        var label: String {
            switch self {
            case .planned: "计划时间"
            case .due: "截止时间"
            }
        }
    }

    enum Weekday: String, CaseIterable, Codable, Sendable, Identifiable {
        case mo = "MO", tu = "TU", we = "WE", th = "TH", fr = "FR", sa = "SA", su = "SU"
        var id: Self { self }
        var label: String {
            switch self {
            case .mo: "周一"
            case .tu: "周二"
            case .we: "周三"
            case .th: "周四"
            case .fr: "周五"
            case .sa: "周六"
            case .su: "周日"
            }
        }
    }

    static let intervals = 1...99
    static let maxRuleLength = 64
    var frequency: Frequency = .daily
    var interval: Int = Self.intervals.lowerBound
    var weekdays: Set<Weekday> = []
    var schedule: Schedule = .regular
    var anchor: Anchor = .planned
    var catchUp = false

    private enum Message {
        static let invalid = Problem("无法识别重复规则，请在 OmniFocus 中核对。")
        static let interval = Problem("重复间隔须在 \(intervals.lowerBound) 至 \(intervals.upperBound) 之间。")
        static let weekdays = Problem("只有固定每周重复时才能指定星期。")
        static let catchUp = Problem("完成后重复不能同时跳过已错过的日期。")
        static let completed = Problem("已完成的任务不能设置重复规则。")
        static let separator = " · ", daySeparator = "、"
        static let skip = "跳过已错过的日期"
    }

    var orderedWeekdays: [Weekday] { Weekday.allCases.filter(weekdays.contains) }

    var summary: String {
        let distance = "\(interval) \(frequency.label)"
        var cadence: String
        switch schedule {
        case .regular:
            cadence = interval == Self.intervals.lowerBound ? "每\(frequency.label)" : "每 \(distance)"
            if !weekdays.isEmpty { cadence += " " + orderedWeekdays.map(\.label).joined(separator: Message.daySeparator) }
        case .afterCompletion:
            cadence = "\(schedule.label) \(distance)"
        }
        var parts = [cadence, anchor.label]
        if catchUp { parts.append(Message.skip) }
        return parts.joined(separator: Message.separator)
    }

    func validate() throws {
        guard Self.intervals.contains(interval) else { throw Message.interval }
        guard weekdays.isEmpty || (schedule == .regular && frequency == .weekly) else { throw Message.weekdays }
        guard !catchUp || schedule == .regular else { throw Message.catchUp }
    }

    func validate(planned: Date?, due: Date?, completed: Bool) throws {
        try validate()
        guard !completed else { throw Message.completed }
        try PlanPolicy.validateDate(planned)
        try PlanPolicy.validateDate(due)
        guard (anchor == .planned ? planned : due) != nil else {
            throw Problem("请先设置首次重复的\(anchor.label)。")
        }
    }
}

extension OmniRepeatRule {
    private enum CodingKeys: CodingKey { case ruleString, schedule, anchor, catchUp }
    private enum Part: String, CaseIterable {
        case frequency = "FREQ", interval = "INTERVAL", weekdays = "BYDAY"
        static let separator: Character = ";", assignment: Character = "=", list: Character = ","

        func pair(_ value: String) -> String { rawValue + String(Self.assignment) + value }
    }

    var ruleString: String {
        var parts = [Part.frequency.pair(frequency.rawValue)]
        if interval != Self.intervals.lowerBound { parts.append(Part.interval.pair(String(interval))) }
        if !weekdays.isEmpty {
            parts.append(Part.weekdays.pair(orderedWeekdays.map(\.rawValue).joined(separator: String(Part.list))))
        }
        return parts.joined(separator: String(Part.separator))
    }

    /// An ordinal weekday, termination condition, or other unsupported field must
    /// never be silently discarded when a rule comes from another client.
    init?(ruleString: String, schedule: Schedule, anchor: Anchor, catchUp: Bool) {
        guard !ruleString.isEmpty, ruleString.utf8.count <= Self.maxRuleLength,
              ruleString.unicodeScalars.allSatisfy(\.isASCII) else { return nil }
        let tokens = ruleString.split(separator: Part.separator, omittingEmptySubsequences: false)
        guard tokens.count <= Part.allCases.count else { return nil }
        var fields = [Part: String]()
        for token in tokens {
            guard let split = token.firstIndex(of: Part.assignment),
                  let key = Part(rawValue: String(token[..<split])) else { return nil }
            let value = String(token[token.index(after: split)...])
            guard !value.isEmpty, fields.updateValue(value, forKey: key) == nil else { return nil }
        }
        guard let name = fields[.frequency], let frequency = Frequency(rawValue: name) else { return nil }
        self.init(frequency: frequency, schedule: schedule, anchor: anchor, catchUp: catchUp)
        if let raw = fields[.interval] {
            guard let count = Int(raw), String(count) == raw else { return nil }
            interval = count
        }
        if let raw = fields[.weekdays] {
            for value in raw.split(separator: Part.list, omittingEmptySubsequences: false) {
                guard let day = Weekday(rawValue: String(value)), weekdays.insert(day).inserted else { return nil }
            }
        }
        do { try validate() } catch { return nil }
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let result = try Self(ruleString: fields.decode(String.self, forKey: .ruleString),
                                    schedule: fields.decode(Schedule.self, forKey: .schedule),
                                    anchor: fields.decode(Anchor.self, forKey: .anchor),
                                    catchUp: fields.decode(Bool.self, forKey: .catchUp)) else { throw Message.invalid }
        self = result
    }

    func encode(to encoder: Encoder) throws {
        try validate()
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(ruleString, forKey: .ruleString)
        try fields.encode(schedule, forKey: .schedule)
        try fields.encode(anchor, forKey: .anchor)
        try fields.encode(catchUp, forKey: .catchUp)
    }
}
