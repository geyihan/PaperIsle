import Foundation
import Testing
@testable import PaperIsle

@Suite("日历时段去重与时间轴使用相同的排期来源")
struct CalendarMirrorCoverageTests {
    private enum Sample {
        static let day = "2026-12-14"
        static let clock = PlanClock(hour: 9, minute: 30)
        static let manual = PlanClock(hour: 14, minute: 15)
        static let title = "整理示例"
        static let remote = "remote", localClock = "manual"
        static let calendar = "calendar", event = "event"
        static let minutes = 30
    }

    @Test("计划版本不变时关闭再开启 OmniFocus，外部提供的时段始终只显示一次")
    func toggleCatalog() throws {
        let day = try WeekPolicy.decode(Sample.day)
        let start = try #require(Sample.clock.exactDate(on: day))
        let task = PlanItem(title: Sample.title, origin: .omniFocus, planned: day,
                            remoteID: Sample.remote, remotePlan: day)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Sample.remote],
                                  parents: [:], plannedDates: [Sample.remote: start])
        let slot = DateInterval(start: start, duration: TimeInterval(Sample.minutes) * GanttSlotPlan.secondsPerMinute)
        let draft = CalendarEventDraft(token: UUID(), calendarID: Sample.calendar, interval: slot, title: task.title)
        var link = CalendarSyncLink(item: task, draft: draft)
        try link.adopt(CalendarEventRecord(token: draft.token, eventID: Sample.event, calendarID: Sample.calendar,
                                           interval: slot, titleHash: draft.titleHash))
        let generation = UUID()
        var coverage = CalendarMirrorCoverage()
        for enabled in [true, false, true] {
            let covered = coverage.scheduled([task], catalog: catalog, generation: generation, omniEnabled: enabled)
            let links = [link.occurrence: link].filter { covered.contains($0.key) }
            let hidden = CalendarMirrorIndex(links: links).contains(
                url: CalendarEventMarker.url(link.token), eventID: Sample.event, calendarID: Sample.calendar,
                start: slot.start, end: slot.end)
            #expect(hidden == enabled)
            let spans = hidden ? [] : [CalendarBusySpan(start: slot.start, end: slot.end, isAllDay: false)]
            let timeline = DayTimelineLayout.build(date: day, items: [task], catalog: enabled ? catalog : nil, busy: spans)
            #expect(timeline.timedBlocks.count + timeline.meetingBlocks.count == 1)
            #expect(CalendarBusyEngine.meetingMinutes(on: day, spans: spans) == (enabled ? .zero : Sample.minutes))
        }
    }

    @Test("OmniFocus 关闭时保留手工时刻的去重，清空时刻后随计划版本失效")
    func localClock() throws {
        let day = try WeekPolicy.decode(Sample.day)
        var task = PlanItem(title: Sample.title, origin: .omniFocus, planned: day, remoteID: Sample.localClock,
                            remotePlan: day, plannedClock: Sample.manual)
        let local = PlanItem(title: Sample.title, planned: day, plannedClock: Sample.clock)
        let catalog = OmniCatalog(folders: [], projects: [], taskIDs: [Sample.localClock], parents: [:])
        var coverage = CalendarMirrorCoverage()
        let generation = UUID()
        for enabled in [true, false] {
            let covered = coverage.scheduled([task, local], catalog: catalog, generation: generation, omniEnabled: enabled)
            #expect(covered == [task.reviewIdentity, local.reviewIdentity])
        }
        task.plannedClock = nil
        let reduced = coverage.scheduled([task, local], catalog: catalog, generation: UUID(), omniEnabled: false)
        #expect(reduced == [local.reviewIdentity])
    }
}
