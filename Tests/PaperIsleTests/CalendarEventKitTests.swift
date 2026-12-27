import Foundation
import IsleCore
import Testing
@testable import PaperIsle

@Suite("Apple 日历关联凭据与写前中断，使用合成记录")
struct CalendarEventKitTests {
    private typealias Evidence = CalendarEventKit.Evidence
    private enum Fixture {
        static let calendar = "test-calendar"
        static let item = "test-event"
        static let other = "another"
        static let name = "示例项目"
        static let title = CalendarSyncPolicy.completionPrefix + String(repeating: "文", count: PlanPolicy.maxTitle)
        static let interval = DateInterval(start: Date(timeIntervalSince1970: 1_800_000_000), duration: 1_800)
        static let fragment = "#extra"
        static let lineBreak = "\n"
    }

    private let token = UUID()
    private var evidence: Evidence {
        .init(calendarID: Fixture.calendar, eventID: Fixture.item, marker: CalendarEventMarker.url(token),
              start: Fixture.interval.start, end: Fixture.interval.end, allDay: false,
              cancelled: false, invitation: false, series: false)
    }

    private func record(_ value: Evidence, title: String? = Fixture.title) throws -> CalendarEventRecord {
        try value.record(token: token, calendarID: Fixture.calendar, eventID: Fixture.item, title: title)
    }

    @Test("完成前缀兼容最长标题，回读新时间和标题摘要，换日历需定向核验新标识")
    func receipt() throws {
        let first = try record(evidence)
        #expect(first.titleHash == LibraryFormat.sha(Data(Fixture.title.utf8)))
        #expect(first.interval == Fixture.interval)
        var changed = evidence
        changed.start = Fixture.interval.end
        changed.end = Fixture.interval.end.addingTimeInterval(Fixture.interval.duration)
        let latest = try record(changed, title: Fixture.other)
        #expect(latest.interval.start == first.interval.end)
        #expect(latest.titleHash != first.titleHash)
        changed.calendarID = Fixture.other
        changed.eventID = Fixture.other
        #expect(throws: CalendarSyncError.self) { try record(changed) }
        let moved = try changed.record(token: token, calendarID: Fixture.other, eventID: nil, title: Fixture.other)
        #expect(moved.eventID == Fixture.other)
        #expect(moved.calendarID == Fixture.other)
    }

    @Test("归属丢失、邀请、全天、取消、重复及无效时段在读取标题前中止")
    func identityBeforeTitle() {
        let changes: [(inout Evidence) -> Void] = [
            { $0.calendarID = nil }, { $0.calendarID = Fixture.other }, { $0.eventID = Fixture.other },
            { $0.marker = nil }, { $0.marker = CalendarEventMarker.url(UUID()) },
            { $0.marker = URL(string: CalendarEventMarker.url(token).absoluteString + Fixture.fragment) },
            { $0.invitation = true }, { $0.cancelled = true }, { $0.allDay = true }, { $0.series = true },
            { $0.start = nil }, { $0.end = nil }, { $0.end = Fixture.interval.start },
            { $0.end = .distantPast }, { $0.start = Date(timeIntervalSinceReferenceDate: .nan) }
        ]
        var readTitle = false
        func title() -> String { readTitle = true; return Fixture.title }
        for change in changes {
            var value = evidence
            change(&value)
            #expect(throws: CalendarSyncError.self) {
                try value.record(token: token, calendarID: Fixture.calendar, eventID: Fixture.item, title: title())
            }
        }
        #expect(!readTitle)
    }

    @Test("已核验归属的日程仍然拒绝空白、换行、超限标题和过长时间")
    func malformedFields() {
        #expect(throws: CalendarSyncError.self) { try record(evidence, title: nil) }
        for title in ["", Fixture.title + Fixture.lineBreak, Fixture.title + Fixture.other] {
            #expect(throws: Problem.self) { try record(evidence, title: title) }
        }
        var value = evidence
        value.end = Fixture.interval.start.addingTimeInterval(TimeInterval(PlanClock.minutesPerDay + 1) * GanttSlotPlan.secondsPerMinute)
        #expect(throws: Problem.self) { try record(value) }
    }

    @Test("恢复写入时仅认领唯一标记，重复或截断的查询拒绝得出结论")
    func uniqueMarker() throws {
        var scan = CalendarEventKit.Search<String>(token: token)
        let unrelated = scan.consider(Fixture.other, marker: CalendarEventMarker.url(UUID()))
        #expect(unrelated)
        #expect(try scan.result() == nil)
        let first = scan.consider(Fixture.item, marker: evidence.marker)
        #expect(first)
        #expect(try scan.result() == Fixture.item)
        let duplicate = scan.consider(Fixture.other, marker: evidence.marker)
        #expect(!duplicate)
        #expect(throws: CalendarSyncError.self) { try scan.result() }
        var truncated = CalendarEventKit.Search<String>(token: token)
        for _ in 0..<MeetingPolicy.maxEvents { _ = truncated.consider(Fixture.other, marker: nil) }
        let beyondLimit = truncated.consider(Fixture.item, marker: evidence.marker)
        #expect(!beyondLimit)
        #expect(throws: CalendarSyncError.self) { try truncated.result() }
    }

    @Test("授权失效在访问系统日历及偏好前中断，返回可撤销的写前失败")
    func revoked() throws {
        let api = CalendarEventKit()
        let prior = try record(evidence)
        let draft = CalendarEventDraft(token: token, calendarID: Fixture.calendar, interval: Fixture.interval,
                                       title: Fixture.title)
        func deny() throws { throw CalendarSyncError.stale }
        let actions: [() throws -> Void] = [
            { _ = try api.save(draft, replacing: nil, authorize: deny) },
            { _ = try api.save(draft, replacing: prior, authorize: deny) },
            { try api.remove(prior, authorize: deny) },
            { _ = try api.createCalendar(name: Fixture.name, accountID: Fixture.other, authorize: deny) }
        ]
        for action in actions {
            do {
                try action()
                Issue.record("失效授权不应写入")
            } catch CalendarSyncError.beforeWrite {
                continue
            }
        }
    }
}
