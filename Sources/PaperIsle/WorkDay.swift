import Foundation
import IsleCore
import OSLog

/// A read-only report from one OmniFocus snapshot. Both sections use the
/// current filter and task states, even when viewing an earlier day.
struct WorkDay: Sendable {
    let date: Date
    let nextDate: Date
    let completed: [PlanItem]
    let upcoming: [PlanItem]
    let filter: OmniTodayIndex.Filter
    let scope: String

    private enum Rules {
        // Gregorian .weekday runs from Sunday through Saturday, independent
        // of the user's region and the calendar's first displayed weekday.
        static let weekdays = PlanPolicy.monday..<PlanPolicy.weekDays
        static let future = Problem("工作日报只能选择今天或之前的日期。")
        static let unavailable = Problem("所选项目或标签已失效，请重新选择筛选范围。")
        static let keyword = "关键词筛选"
    }

    static func make(items: [PlanItem], catalog: OmniCatalog, filter: OmniTodayIndex.Filter,
                     date: Date, now: Date = .now) throws -> Self {
        try Task.checkCancellation()
        let start = try selectedDay(date, now: now)
        let next = try nextWorkday(after: start)
        let index = try OmniTodayIndex(catalog: catalog, items: items)
        let day = try Self(index: index, filter: filter, start: start, next: next)
        Desktop.log.debug("OmniFocus daily report prepared, completed \(day.completed.count, privacy: .public), upcoming \(day.upcoming.count, privacy: .public)")
        return day
    }

    private init(index: OmniTodayIndex, filter: OmniTodayIndex.Filter,
                 start: Date, next: DateInterval) throws {
        date = start
        nextDate = next.start
        self.filter = filter
        let selected = try index.page(now: start, filter: filter)
        scope = try Self.scope(for: filter, in: selected)
        completed = selected.rows(in: .completed).map(\.item)

        // Deadline groups take precedence over .planned. Check the local
        // schedule in every pending group and exclude deadline-only tasks.
        let page = try index.page(now: next.start, filter: filter)
        var pending = [PlanItem]()
        for group in OmniTodayIndex.Group.allCases where group != .completed {
            for row in page.rows(in: group) {
                try Task.checkCancellation()
                if let planned = row.item.planned, planned >= next.start, planned < next.end {
                    pending.append(row.item)
                }
            }
        }
        upcoming = pending
    }

    /// History moves by civil days, including weekends with completed work.
    static func previousOrNext(_ date: Date, by offset: Int, now: Date = .now) -> Date? {
        guard offset == WeekPolicy.prior || offset == WeekPolicy.next,
              let start = try? selectedDay(date, now: now),
              let shifted = PlanPolicy.calendar.date(byAdding: .day, value: offset, to: start) else { return nil }
        return try? selectedDay(shifted, now: now)
    }

    private static func selectedDay(_ date: Date, now: Date) throws -> Date {
        try PlanPolicy.validateDate(date)
        try PlanPolicy.validateDate(now)
        let start = PlanPolicy.calendar.startOfDay(for: date)
        guard start <= now else { throw Rules.future }
        return start
    }

    private static func nextWorkday(after start: Date) throws -> DateInterval {
        let calendar = PlanPolicy.calendar
        var candidate = start
        for _ in .zero..<PlanPolicy.weekDays {
            guard let date = calendar.date(byAdding: .day, value: WeekPolicy.next, to: candidate) else {
                throw PlanPolicy.invalid
            }
            try PlanPolicy.validateDate(date)
            if Rules.weekdays.contains(calendar.component(.weekday, from: date)) {
                return PlanFilter(scope: .day, focus: date).interval
            }
            candidate = date
        }
        throw PlanPolicy.invalid
    }

    private static func scope(for filter: OmniTodayIndex.Filter, in page: OmniTodayIndex.Page) throws -> String {
        // Picker labels can include raw identifiers for duplicate paths.
        // The external scope exposes only names and the presence of a query.
        var parts = [String]()
        switch filter.project {
        case .all: parts.append(OmniTodayUI.allProjects)
        case .inbox: parts.append(OmniSyncUI.inbox)
        case .project(let id):
            guard let project = page.projects.first(where: { $0.id == id }) else { throw Rules.unavailable }
            parts.append(PlanGroup.project.label + PlanReport.Format.space + project.fullName)
        }
        switch filter.tag {
        case .all: parts.append(OmniTodayUI.allTags)
        case .untagged: parts.append(PlanGroup.tag.unassigned)
        case .tag(let id):
            guard let tag = page.tags.first(where: { $0.id == id }) else { throw Rules.unavailable }
            parts.append(PlanGroup.tag.label + PlanReport.Format.space + tag.fullName)
        }
        if !filter.query.clean.isEmpty { parts.append(Rules.keyword) }
        return parts.joined(separator: PlanReport.Format.separator)
    }
}
