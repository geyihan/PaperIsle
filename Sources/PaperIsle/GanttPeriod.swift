import Foundation

enum GanttZoom: String, CaseIterable, Identifiable, Sendable {
    case day = "日", week = "周", month = "月"
    var id: Self { self }

    fileprivate var unit: Calendar.Component {
        switch self {
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        }
    }

    fileprivate var pageSize: Int {
        switch self {
        case .day: GanttPeriod.Rules.dayWeeks * PlanPolicy.weekDays
        case .week: GanttPeriod.Rules.weekCount
        case .month: GanttPeriod.Rules.monthCount
        }
    }
}

/// Horizontal coordinates are fractions of civil days, independent of elapsed
/// seconds. Freeze the local zone until the next request rebuilds the period.
struct GanttPeriod: Equatable, Sendable {
    fileprivate enum Rules {
        static let dayWeeks = 2, weekCount = 8, monthCount = 6
        static let maxDays = monthCount * 31
        static let weekdays = PlanPolicy.monday..<PlanPolicy.weekDays
        static let separator = " – "
        static let firstMonth = 1

        static func monthDay(_ day: Date, _ calendar: Calendar) -> String {
            "\(calendar.component(.month, from: day))/\(calendar.component(.day, from: day))"
        }

        static func title(_ first: Date, _ last: Date, _ zoom: GanttZoom, _ calendar: Calendar) -> String {
            let year = calendar.component(.year, from: first), endYear = calendar.component(.year, from: last)
            if zoom == .month {
                let from = calendar.component(.month, from: first), to = calendar.component(.month, from: last)
                return "\(year) 年 \(from) 月" + separator + "\(to) 月"
            }
            let crossing = year == endYear ? "" : "\(endYear) 年 "
            return "\(year) 年 " + monthDay(first, calendar) + separator + crossing + monthDay(last, calendar)
        }
    }

    struct Band: Equatable, Sendable {
        let start: Double
        let end: Double
        let weekend: Bool
        let today: Bool
    }

    struct Tick: Equatable, Sendable {
        let label: String
        let detail: String
        let start: Double
        let end: Double
        let weekend: Bool
        let today: Bool
    }

    let focus: Date
    let zoom: GanttZoom
    let title: String
    let interval: DateInterval
    let ticks: [Tick]
    let dayBands: [Band]
    private let calendar: Calendar
    private let days: [Date]

    init(focus: Date, zoom: GanttZoom, now: Date = .now, timeZone: TimeZone = .current) throws {
        try PlanPolicy.validateDate(focus)
        try PlanPolicy.validateDate(now)
        var cal = PlanPolicy.calendar
        cal.timeZone = timeZone
        let first: Date
        switch zoom {
        case .day, .week:
            guard let monday = cal.dateInterval(of: .weekOfYear, for: focus)?.start else { throw PlanPolicy.invalid }
            first = monday
        case .month:
            let month = cal.component(.month, from: focus)
            let offset = month <= Rules.monthCount ? Int.zero : Rules.monthCount
            guard let start = cal.date(from: DateComponents(year: cal.component(.year, from: focus),
                                                            month: Rules.firstMonth + offset))
            else { throw PlanPolicy.invalid }
            first = start
        }
        guard let limit = cal.date(byAdding: zoom.unit, value: zoom.pageSize, to: first) else {
            throw PlanPolicy.invalid
        }
        let end = cal.startOfDay(for: limit)
        guard first <= focus, focus < end else { throw PlanPolicy.invalid }
        var dates = [Date](), cursor = first
        while cursor < end {
            guard dates.count < Rules.maxDays,
                  let next = cal.dateInterval(of: .day, for: cursor)?.end, next > cursor, next <= end
            else { throw PlanPolicy.invalid }
            dates.append(cursor)
            cursor = next
        }
        guard let last = dates.last else { throw PlanPolicy.invalid }
        let count = Double(dates.count), today = cal.startOfDay(for: now)
        let bands = dates.enumerated().map { index, date in
            Band(start: Double(index) / count, end: Double(index + 1) / count,
                 weekend: !Rules.weekdays.contains(cal.component(.weekday, from: date)), today: date == today)
        }
        var labels = [Tick]()
        var lower = dates.startIndex
        while lower < dates.endIndex {
            let day = dates[lower]
            guard let tick = cal.dateInterval(of: zoom.unit, for: day) else { throw PlanPolicy.invalid }
            var upper = lower
            while upper + 1 < dates.endIndex, dates[upper + 1] < tick.end { upper += 1 }
            let text: String, detail: String
            switch zoom {
            case .day:
                text = String(cal.component(.day, from: day))
                let weekday = cal.component(.weekday, from: day) - 1
                guard PlanCalendarLayout.weekDays.indices.contains(weekday) else { throw PlanPolicy.invalid }
                detail = PlanCalendarLayout.weekDays[weekday]
            case .week:
                text = Rules.monthDay(day, cal)
                detail = "至" + Rules.monthDay(dates[upper], cal)
            case .month:
                text = "\(cal.component(.month, from: day)) 月"
                detail = String(cal.component(.year, from: day))
            }
            labels.append(Tick(label: text, detail: detail, start: bands[lower].start, end: bands[upper].end,
                               weekend: zoom == .day && bands[lower].weekend, today: day <= now && now < tick.end))
            lower = upper + 1
        }
        self.calendar = cal
        self.focus = cal.startOfDay(for: focus)
        self.zoom = zoom
        title = Rules.title(first, last, zoom, cal)
        interval = DateInterval(start: first, end: end)
        days = dates
        dayBands = bands
        ticks = labels
    }

    func shifted(by offset: Int) -> Date? {
        guard offset == WeekPolicy.prior || offset == WeekPolicy.next,
              let date = calendar.date(byAdding: zoom.unit, value: zoom.pageSize * offset, to: focus) else { return nil }
        if offset == WeekPolicy.prior && interval.start <= PlanPolicy.earliest { return nil }
        if offset == WeekPolicy.next && interval.end > PlanPolicy.latest { return nil }
        return min(PlanPolicy.latest, max(PlanPolicy.earliest, calendar.startOfDay(for: date)))
    }

    /// Point and bar anchors share the precomputed day boundaries. Binary
    /// search avoids repeating calendar conversion for each visible task.
    private func band(at date: Date) -> Band {
        var lower = days.startIndex, upper = days.endIndex
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            if days[middle] > date { upper = middle } else { lower = middle }
        }
        return dayBands[lower]
    }

    func position(of date: Date) -> Double? {
        guard date >= interval.start, date < interval.end, (try? PlanPolicy.validateDate(date)) != nil else { return nil }
        let band = band(at: date)
        return (band.start + band.end) / 2
    }

    /// Invert the exact grid drawn by the canvas. The last midnight belongs
    /// to the next page. A local day need not last 24 hours.
    func dragTarget(x: CGFloat, width: CGFloat, planned: Date, deadline: Date?) -> GanttDragTarget? {
        guard zoom != .month, width.isFinite, x.isFinite, x >= .zero, x < width,
              position(of: planned) != nil, (try? PlanPolicy.validateDate(deadline)) != nil else { return nil }
        var lower = days.startIndex, upper = days.endIndex
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            if dayBands[middle].start * width > x { upper = middle } else { lower = middle }
        }
        let day = days[lower]
        guard (try? PlanPolicy.validateDate(day)) != nil,
              let distance = calendar.dateComponents([.day], from: calendar.startOfDay(for: planned), to: day).day
        else { return nil }
        return GanttDragTarget(day: day, distance: distance, conflict: deadline.map { $0 < day } ?? false)
    }

    /// A scheduled window includes both civil dates. The viewport excludes
    /// the next page's midnight. Clamp intersecting bars, never point markers.
    func span(from: Date, to: Date) -> Range<Double>? {
        guard from < interval.end, to >= interval.start,
              (try? PlanPolicy.validateDate(from)) != nil, (try? PlanPolicy.validateDate(to)) != nil,
              from <= to || calendar.isDate(from, inSameDayAs: to) else { return nil }
        return band(at: from).start..<band(at: to).end
    }
}
