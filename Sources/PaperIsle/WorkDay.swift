import Foundation
import IsleCore
import OSLog

/// A read-only report from one plan snapshot. All sections use the
/// current filter and task states, even when viewing an earlier day.
struct WorkDay: Sendable {
    let date: Date
    let nextDate: Date
    let completed: [PlanItem]
    let overdue: [PlanItem]
    let pending: [PlanItem]
    let opened: Date
    let upcoming: [PlanItem]
    let overlappingUpcoming: Set<UUID>
    let filter: OmniTodayIndex.Filter
    let scope: String

    private enum Rules {
        // Gregorian .weekday runs from Sunday through Saturday, independent
        // of the user's region and the calendar's first displayed weekday.
        static let weekdays = PlanPolicy.monday..<PlanPolicy.weekDays
        static let future = Problem("工作日报只能选择今天或之前的日期。")
        static let unavailable = OmniFolderIndex.unavailable
        static let folder = "文件夹"
        static let keyword = "关键词筛选"
    }

    static func make(items: [PlanItem], catalog: OmniCatalog, filter: OmniTodayIndex.Filter,
                     date: Date, now: Date = .now, workScope: PlanWorkScope = .init()) throws -> Self {
        try Task.checkCancellation()
        try filter.validateSources()
        let start = try selectedDay(date, now: now)
        let next = try nextWorkday(after: start)
        let index = try OmniTodayIndex(catalog: catalog, items: items, workScope: workScope)
        let day = try Self(index: index, filter: filter, start: start, next: next, now: now)
        Desktop.log.debug("Daily report prepared, sources \(filter.sources.rawValue, privacy: .public), completed \(day.completed.count, privacy: .public), pending \(day.pending.count, privacy: .public), overdue \(day.overdue.count, privacy: .public), upcoming \(day.upcoming.count, privacy: .public)")
        return day
    }

    private init(index: OmniTodayIndex, filter: OmniTodayIndex.Filter,
                 start: Date, next: DateInterval, now: Date) throws {
        date = start
        opened = now
        nextDate = next.start
        self.filter = filter
        let selected = try index.page(now: start, filter: filter)
        scope = try Self.scope(for: filter, in: selected.selection)
        completed = selected.rows(in: .completed).compactMap { row in
            guard let instant = row.item.completed, instant <= now else { return nil }
            return row.reportItem
        }

        // The selected page was evaluated at local midnight. Its dueToday
        // rows fall strictly before the next midnight, so comparing with
        // opening time also classifies all historical deadlines correctly.
        if filter.folderID != nil {
            var late = selected.rows(in: .overdue).map(\.reportItem)
            var due = [PlanItem]()
            for row in selected.rows(in: .dueToday) {
                try Task.checkCancellation()
                guard let deadline = row.item.due else { throw PlanPolicy.invalid }
                if deadline < now { late.append(row.reportItem) } else { due.append(row.reportItem) }
            }
            overdue = late
            pending = due + selected.rows(in: .planned).map(\.reportItem)
        } else {
            overdue = []
            pending = []
        }

        // Deadline groups take precedence over .planned. Check the local
        // schedule in every group. A borrowed date is not an independent plan.
        let page = try index.page(now: next.start, filter: filter)
        var plans = [PlanItem]()
        for group in OmniTodayIndex.Group.allCases where group != .completed {
            for row in page.rows(in: group) {
                try Task.checkCancellation()
                if let planned = row.item.planned, planned >= next.start, planned < next.end {
                    plans.append(row.reportItem)
                }
            }
        }
        upcoming = plans
        let todayIDs = Set(pending.map(\.id)).union(overdue.map(\.id))
        overlappingUpcoming = todayIDs.intersection(plans.map(\.id))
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

    static func scope(for filter: OmniTodayIndex.Filter, in page: OmniTodayIndex.Selection,
                      exportFolders: [String: String]? = nil) throws -> String {
        // Picker labels can include raw identifiers for duplicate paths.
        // The external scope exposes only names and the presence of a query.
        guard !page.unavailable else { throw Rules.unavailable }
        var parts = [String]()
        if page.workScoped { parts.append(PlanReport.Format.workScope) }
        if let folder = page.folderLabel {
            parts.append(filter.sources.label)
            if let exportFolders {
                guard let id = filter.folderID, let label = exportFolders[id] else { throw Rules.unavailable }
                parts.append(Rules.folder + PlanReport.Format.space + label)
            } else { parts.append(Rules.folder + PlanReport.Format.space + folder) }
        }
        switch filter.project {
        case .all: parts.append(OmniTodayUI.allProjects)
        case .inbox: parts.append(OmniSyncUI.inbox)
        case .project(let id):
            guard let project = page.projects.first(where: { $0.id == id }) else { throw Rules.unavailable }
            let label = page.reportOwners == nil && exportFolders == nil ? project.fullName : project.name
            parts.append(PlanGroup.project.label + PlanReport.Format.space + label)
        }
        switch filter.tag {
        case .all: parts.append(OmniTodayUI.allTags)
        case .untagged: parts.append(PlanGroup.tag.unassigned)
        case .tag(let id):
            guard let tag = page.tags.first(where: { $0.id == id }) else { throw Rules.unavailable }
            let label = page.reportOwners == nil && exportFolders == nil ? tag.fullName : tag.name
            parts.append(PlanGroup.tag.label + PlanReport.Format.space + label)
        }
        if !filter.query.clean.isEmpty { parts.append(Rules.keyword) }
        return parts.joined(separator: PlanReport.Format.separator)
    }
}
