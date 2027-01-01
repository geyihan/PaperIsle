import Foundation
import Testing
@testable import PaperIsle

@Suite("今日清单与时间轴交互")
struct TodayAgendaTests {
    private enum F {
        static let day = "2026-12-28", title = "课程练习"
        static let clock = PlanClock(hour: 10, minute: .zero)
        static let minute = GanttSlotPlan.secondsPerMinute
        static let length = TimeInterval(PlanCapacitySettings.defaultBlock) * minute
        static let second: TimeInterval = 1
    }
    let session = UUID(), version = UUID(), task = UUID()
    let window: DateInterval
    init() throws {
        let day = try WeekPolicy.decode(F.day)
        window = DateInterval(start: try #require(F.clock.exactDate(on: day)), duration: F.length)
    }

    @Test("只有当前清单中单条、同会话、同版本的可见任务可投到仍开放的分钟时段")
    func checkDrop() {
        let row = PlanDragPayload(sessionID: session, storeGeneration: version, taskID: task, fromBacklog: true)
        func accepts(_ payload: [PlanDragPayload], slot: DateInterval? = nil, present: Date? = nil) -> Bool {
            TodayAgenda.accepts(payload, session: session, version: version, visible: [task],
                                opening: slot ?? window, windows: [window], now: present ?? window.start)
        }
        #expect(accepts([row]))
        #expect(!accepts([]))
        #expect(!accepts([row, row]))
        #expect(!accepts([row], present: window.start.addingTimeInterval(F.second)))
        let exactMinute = DateInterval(start: window.start, duration: F.minute)
        let mismatches = [
            exactMinute,
            DateInterval(start: window.start, duration: F.length + F.minute),
            DateInterval(start: window.start.addingTimeInterval(F.minute), duration: F.length)
        ]
        for slot in mismatches {
            // Swift 6.3 can discard the result of a call with an inferred .init inside #expect.
            let accepted: Bool = accepts([row], slot: slot)
            #expect(!accepted, "候选时段与清单不一致：\(slot)")
        }
        #expect(TodayAgenda.accepts([row], session: session, version: version, visible: [task],
                                    opening: exactMinute, windows: [exactMinute], now: window.start))
        for other in [
            PlanDragPayload(sessionID: UUID(), storeGeneration: version, taskID: task, fromBacklog: true),
            PlanDragPayload(sessionID: session, storeGeneration: UUID(), taskID: task, fromBacklog: true),
            PlanDragPayload(sessionID: session, storeGeneration: version, taskID: UUID(), fromBacklog: true),
            PlanDragPayload(sessionID: session, storeGeneration: version, taskID: task, fromBacklog: false),
            PlanDragPayload(sessionID: session, storeGeneration: version, taskID: task, fromBacklog: true, partID: UUID())
        ] { #expect(!accepts([other])) }
        let short = DateInterval(start: window.start, duration: F.second)
        #expect(!TodayAgenda.accepts([row], session: session, version: version, visible: [task],
                                     opening: short, windows: [short], now: window.start))
    }

    @Test("同一分段标识在不同任务之间不会相互覆盖，定位按当前、下一段、最近结束排序")
    func locate() {
        let first = UUID(), next = UUID(), other = UUID()
        let later = DateInterval(start: window.end, duration: F.length)
        let rows = TodayAgenda.lines(blocks: [
            .init(taskID: task, partID: next, title: F.title, detail: "", interval: later),
            .init(taskID: other, partID: first, title: F.title, detail: "", interval: window),
            .init(taskID: task, partID: first, title: F.title, detail: "", interval: window)
        ], meetings: [window], windows: [.init(start: later.end, duration: F.length)], now: window.end)
        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(rows.map(\.interval.start) == rows.map(\.interval.start).sorted())
        #expect(TodayAgenda.Line.target(in: rows, taskID: task, at: window.start) == .task(task, first))
        #expect(TodayAgenda.Line.target(in: rows, taskID: task, at: window.end) == .task(task, next))
        #expect(TodayAgenda.Line.target(in: rows, taskID: task, at: later.end) == .task(task, next))
        #expect(TodayAgenda.Line.target(in: rows, taskID: UUID(), at: window.end) == nil)
    }
}
