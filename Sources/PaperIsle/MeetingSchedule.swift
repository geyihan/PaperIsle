import SwiftUI
import IsleCore

enum MeetingSchedule {
    static let confirm = "核对日程冲突"
    static let warning = "与所选日历的会议重叠"
    static let unknown = "日历范围或权限已变，无法完整核对冲突。"
    static let proceed = "仍按此时间安排"
    static let detail = "会议保持原时间。继续后按原流程确认任务排期。"
    static let add = "加入日历占用", remove = "移除日历占用"
    static let privacy = "仅统计所选日历，排除「仅显示」的日历，不按客户筛选。不包含标题和地点，不计入任务工时。"
    static let heading = "## 会议占用（所选日历，不限客户）"
    static let debounce: Duration = .milliseconds(250)
    static let unavailable = Problem("无法完整读取本期日历，未加入会议统计。请核对权限和所选日历。")

    static func interval(day: Date, clock: PlanClock, minutes: Int,
                         calendar: Calendar = PlanPolicy.calendar) throws -> DateInterval {
        try PlanPolicy.validateDate(day)
        guard PlanCapacitySettings.estimatedRange.contains(minutes),
              let start = clock.exactDate(on: day, in: calendar.timeZone) else { throw PlanPolicy.invalid }
        let reserved = max(minutes, DayTimelineLayout.minBlockMinutes)
        let end = start.addingTimeInterval(TimeInterval(reserved) * GanttSlotPlan.secondsPerMinute)
        try PlanPolicy.validateDate(end)
        return DateInterval(start: start, end: end)
    }

    /// A local override wins. Keep the final seconds of a synced time block
    /// reserved as in GanttSlotPlan, without moving the displayed minute.
    static func interval(for item: PlanItem, catalog: OmniCatalog?, settings: PlanCapacitySettings,
                         calendar: Calendar = PlanPolicy.calendar) throws -> DateInterval? {
        guard let day = item.planned,
              let clock = DayTimelineLayout.resolvedClock(for: item, on: day, catalog: catalog, calendar: calendar)
        else { return nil }
        let minutes = PlanTimeModel.effectiveEstimatedMinutes(for: item, catalog: catalog) ?? settings.defaultBlockMinutes
        let block = try interval(day: day, clock: clock, minutes: minutes, calendar: calendar)
        let offset = try DayTimelineLayout.syncedOffset(for: item, start: block.start, catalog: catalog)
        let end = block.end.addingTimeInterval(offset)
        try PlanPolicy.validateDate(end)
        return DateInterval(start: block.start, end: end)
    }

    static func notice(for interval: DateInterval, feed: CalendarBusyFeed.Result) -> String? {
        guard feed.status == .ready else { return unknown }
        for span in feed.spans where !span.displayOnly && !span.isAllDay && span.start < span.end {
            if CalendarBusyEngine.overlaps(interval, DateInterval(start: span.start, end: span.end)) {
                return warning
            }
        }
        return nil
    }

    struct Confirmation {
        let proposal: DayTimelineTimeProposal
        let notice: String
        let request: PlanRequest
    }
}

struct MeetingWarningLabel: View {
    let interval: DateInterval
    @UIState private var message: String?
    @UIState private var revision = UUID()
    private struct Input: Equatable { let range: DateInterval; let revision: UUID }
    var body: some View {
        VStack {
            if let message {
                Label(message, systemImage: CalendarBusyFeed.warningIcon).font(.callout).foregroundStyle(.orange)
            }
        }
        .onReceive(CalendarBusyFeed.changes) { _ in revision = UUID() }
        .task(id: Input(range: interval, revision: revision)) {
            message = nil
            guard CalendarBusyFeed.enabled else { return }
            do {
                try await Task.sleep(for: MeetingSchedule.debounce)
                let range = interval
                let worker = Task.detached { CalendarBusyFeed.query(range) }
                let result = await withTaskCancellationHandler(operation: { await worker.value },
                                                                 onCancel: { worker.cancel() })
                try Task.checkCancellation()
                message = MeetingSchedule.notice(for: range, feed: result)
            } catch { return }
        }
    }
}

/// Only a total is incorporated into a report. The grant snapshot is
/// ephemeral and never enters the report archive or a writing request.
struct MeetingSummary: Equatable, Sendable {
    let request: MeetingRequest
    let weekly: Bool
    let minutes: Int
    let allDay: Int

    static func period(_ request: MeetingRequest, weekly: Bool) throws -> DateInterval {
        var calendar = PlanPolicy.calendar
        calendar.timeZone = request.zone
        // A civil day can begin at 01:00. Advancing that wall clock by a day
        // would include the next day's first hour in the current report.
        guard weekly else { return request.day }
        var end = request.day.end
        for _ in 1..<PlanPolicy.weekDays {
            guard let next = calendar.dateInterval(of: .day, for: end)?.end, next > end
            else { throw MeetingSchedule.unavailable }
            end = next
        }
        return DateInterval(start: request.day.start, end: end)
    }

    static func read(_ request: MeetingRequest, weekly: Bool) throws -> Self {
        try request.check()
        let range = try period(request, weekly: weekly)
        let result = try Self(request: request, weekly: weekly, feed: CalendarBusyFeed.query(range))
        try request.check()
        return result
    }

    init(request: MeetingRequest, weekly: Bool, feed: CalendarBusyFeed.Result) throws {
        let range = try Self.period(request, weekly: weekly)
        guard feed.status == .ready, feed.spans.count <= GanttSlotPlan.maxEvents,
              feed.spans.allSatisfy({ $0.start >= range.start && $0.end <= range.end && $0.start < $0.end })
        else { throw MeetingSchedule.unavailable }
        var calendar = PlanPolicy.calendar
        calendar.timeZone = request.zone
        var day = range.start, total = 0
        while day < range.end {
            try Task.checkCancellation()
            let merged = CalendarBusyEngine.clampedIntervals(on: day, spans: feed.spans, calendar: calendar)
            let seconds = merged.reduce(TimeInterval.zero) { $0 + $1.duration }
            total += Int((seconds / GanttSlotPlan.secondsPerMinute).rounded())
            guard let next = calendar.dateInterval(of: .day, for: day)?.end, next > day
            else { throw MeetingSchedule.unavailable }
            day = next
        }
        self.request = request
        self.weekly = weekly
        minutes = total
        allDay = feed.spans.filter { $0.isAllDay && !$0.displayOnly }.count
    }

    func appending(to report: PlanReport) throws -> PlanReport {
        let gap = PlanReport.Format.paragraph
        let section = gap + MeetingSchedule.heading + gap +
            "忙碌时长 " + PlanTimeModel.formatMinutes(minutes) + " · 全天日程 " + String(allDay) + " 项" +
            gap + MeetingSchedule.privacy
        let markdown = report.markdown + section
        guard markdown.count <= Policy.maxNote, markdown.utf8.count <= Policy.maxRecord else { throw PlanReport.Format.large }
        try MarkdownPolicy.validate(markdown)
        return PlanReport(title: report.title, body: report.body + section, markdown: markdown)
    }
}
