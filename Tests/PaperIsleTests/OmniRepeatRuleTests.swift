import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("OmniFocus 重复规则与传输格式")
struct OmniRepeatRuleTests {
    private typealias Rule = OmniRepeatRule
    private enum Sample {
        static let first = Date(timeIntervalSince1970: 1_800_000_000)
        static let daily = "FREQ=DAILY"
        static let biweekly = "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE,FR"
        static let unsupported = [
            "", "DAILY", "FREQ=", "INTERVAL=1", "FREQ=HOURLY", "FREQ=DAILY\n", " FREQ=DAILY", "FREQ=WEE\u{212A}LY",
            "FREQ=DAILY;", "FREQ=DAILY;;INTERVAL=1", "FREQ=DAILY;FREQ=DAILY", "FREQ=DAILY;INTERVAL=2;INTERVAL=2",
            "FREQ=DAILY;INTERVAL=0", "FREQ=DAILY;INTERVAL=-1", "FREQ=DAILY;INTERVAL=+2", "FREQ=DAILY;INTERVAL=01",
            "FREQ=DAILY;INTERVAL=1.5", "FREQ=DAILY;INTERVAL=100", "FREQ=DAILY;INTERVAL=999999999999999999999",
            "FREQ=DAILY;COUNT=5", "FREQ=MONTHLY;BYMONTHDAY=15", "FREQ=YEARLY;UNTIL=20300101",
            "FREQ=MONTHLY;BYDAY=1MO", "FREQ=DAILY;BYDAY=MO", "FREQ=WEEKLY;BYDAY=",
            "FREQ=WEEKLY;BYDAY=MO,MO", "FREQ=WEEKLY;BYDAY=MO,", "FREQ=WEEKLY;BYDAY=MO,,TU",
            "FREQ=WEEKLY;BYDAY=MO,XX", "FREQ=WEEKLY;BYDAY=MO;BYDAY=TU",
            String(repeating: "A", count: Rule.maxRuleLength + 1)
        ]
    }

    @Test("默认每日重复，固定每周按星期排序，间隔 1 采用简写")
    func canonicalEncoding() throws {
        #expect(Rule().ruleString == Sample.daily)
        let rule = Rule(frequency: .weekly, interval: 2, weekdays: [.fr, .we, .mo], anchor: .due, catchUp: true)
        #expect(rule.orderedWeekdays == [.mo, .we, .fr])
        #expect(rule.ruleString == Sample.biweekly)
        #expect(rule.summary.contains("周一、周三、周五"))
        let bytes = try JSONEncoder().encode(rule)
        let actual = try #require(JSONSerialization.jsonObject(with: bytes) as? NSDictionary)
        let expected: [String: Any] = ["ruleString": Sample.biweekly, "anchor": "due",
                                       "schedule": "regular", "catchUp": true]
        #expect(actual.isEqual(to: expected))
        let external = Rule(ruleString: "BYDAY=FR,MO,WE;FREQ=WEEKLY;INTERVAL=1",
                            schedule: .regular, anchor: .due, catchUp: false)
        #expect(external?.ruleString == "FREQ=WEEKLY;BYDAY=MO,WE,FR")
    }

    @Test("完整频率、日期基准和周期边界的往返一致")
    func roundTrip() throws {
        for frequency in Rule.Frequency.allCases {
            for schedule in Rule.Schedule.allCases {
                for anchor in Rule.Anchor.allCases {
                    for interval in [Rule.intervals.lowerBound, Rule.intervals.upperBound] {
                        let selected = frequency == .weekly && schedule == .regular
                        let days: Set<Rule.Weekday> = selected ? Set(Rule.Weekday.allCases) : []
                        let rule = Rule(frequency: frequency, interval: interval, weekdays: days,
                                        schedule: schedule, anchor: anchor, catchUp: schedule == .regular)
                        try rule.validate(planned: Sample.first, due: Sample.first, completed: false)
                        let bytes = try JSONEncoder().encode(rule)
                        #expect(try JSONDecoder().decode(Rule.self, from: bytes) == rule)
                        #expect(rule.ruleString.utf8.count <= Rule.maxRuleLength)
                        #expect(rule.summary.contains(anchor.label))
                    }
                }
            }
        }
    }

    @Test("无效和复杂的外部规则不能被简化为可编辑规则")
    func unsupportedRules() {
        for raw in Sample.unsupported {
            #expect(Rule(ruleString: raw, schedule: .regular, anchor: .planned, catchUp: false) == nil)
        }
        #expect(Rule(ruleString: Sample.biweekly, schedule: .afterCompletion, anchor: .due, catchUp: false) == nil)
        #expect(Rule(ruleString: Sample.daily, schedule: .afterCompletion, anchor: .planned, catchUp: true) == nil)
    }

    @Test("越界间隔、跨周期选择星期和完成后跳过不允许提交")
    func invalidRequestsFailBeforeEncoding() {
        let invalid = [
            Rule(interval: Rule.intervals.lowerBound - 1), Rule(interval: Rule.intervals.upperBound + 1),
            Rule(frequency: .yearly, weekdays: [.we]), Rule(frequency: .weekly, weekdays: [.mo], schedule: .afterCompletion),
            Rule(schedule: .afterCompletion, catchUp: true)
        ]
        for rule in invalid {
            #expect(throws: Problem.self) { try rule.validate() }
            #expect(throws: Problem.self) { try JSONEncoder().encode(rule) }
        }
    }

    @Test("首次时间需与锚点一致，不允许已完成或无效的日期")
    func anchorDate() throws {
        let planned = Rule()
        let due = Rule(schedule: .afterCompletion, anchor: .due)
        try planned.validate(planned: Sample.first, due: nil, completed: false)
        try due.validate(planned: nil, due: Sample.first, completed: false)
        #expect(throws: Problem.self) { try planned.validate(planned: nil, due: Sample.first, completed: false) }
        #expect(throws: Problem.self) { try due.validate(planned: Sample.first, due: nil, completed: false) }
        #expect(throws: Problem.self) { try due.validate(planned: nil, due: Sample.first, completed: true) }
        for invalid in [Date.distantFuture, Date(timeIntervalSince1970: .nan)] {
            #expect(throws: Problem.self) { try planned.validate(planned: invalid, due: nil, completed: false) }
        }
    }

    @Test("传输字段缺失或枚举越界时拒绝解码")
    func invalidWireFormat() throws {
        let valid: [String: Any] = ["ruleString": Sample.daily, "anchor": "planned", "schedule": "regular", "catchUp": false]
        let changes: [String: Any] = ["ruleString": "FREQ=DAILY;COUNT=2", "anchor": "defer",
                                      "schedule": "sometimes", "catchUp": "false"]
        for (key, value) in changes {
            var row = valid
            row[key] = value
            let invalid = try JSONSerialization.data(withJSONObject: row)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(Rule.self, from: invalid) }
            row.removeValue(forKey: key)
            let missing = try JSONSerialization.data(withJSONObject: row)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(Rule.self, from: missing) }
        }
    }
}
