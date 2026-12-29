import Foundation

/// The reservation belongs to the selected dates. The estimate belongs to
/// the whole task. Only the work log supplies actual time.
struct TaskBoardCardDetail {
    private enum Copy {
        static let separator = " · ", line = "\n", range = "–"
        static let first = 1
        static func part(_ number: Int, of total: Int) -> String { "第 \(number)/\(total) 段" }
        static func parts(_ count: Int, of total: Int) -> String { "本期排 \(count)/\(total) 段" }
        static func estimate(_ minutes: Int) -> String { "总估时 \(PlanTimeModel.formatMinutes(minutes))" }
        static func actual(_ seconds: Int) -> String { "本期实耗 \(PlanWorkFormat.duration(seconds))" }
        static func scheduled(_ date: Date) -> String { "计划 \(date.formatted(Desktop.dateFormat))" }
        static func duration(from start: Date, through end: Date, inherited: Bool, clock: PlanClock?) -> String {
            let sameYear = PlanPolicy.calendar.isDate(start, equalTo: end, toGranularity: .year)
            let style = sameYear ? Desktop.dateFormat : Desktop.dateFormat.year()
            let label = inherited ? "随上级" : "工期"
            let dates = label + " " + start.formatted(style) + range + end.formatted(style)
            return clock.map { dates + separator + "首日 " + $0.label } ?? dates
        }
        static func due(_ date: Date) -> String { "截止 \(date.formatted(Desktop.dateFormat))" }
    }

    let schedule: String?
    let slots: String?
    let actual: String?
    let time: String?
    let date: String?

    init(_ card: TaskBoardScope.Card, metrics: TaskBoardPeriod.Metrics, period: TaskBoardPeriod) {
        let item = card.item
        let parts = item.scheduleParts ?? []
        actual = metrics.actualSeconds > .zero || item.workLog != nil ? Copy.actual(metrics.actualSeconds) : nil
        let fields = [actual, card.estimatedMinutes.map(Copy.estimate)].compactMap { $0 }
        time = fields.isEmpty ? nil : fields.joined(separator: Copy.separator)
        date = card.finished ? item.completed?.formatted(Desktop.dateFormat.year()) : card.deadline.map(Copy.due)
        guard !card.finished else { schedule = nil; slots = nil; return }

        if let first = parts.first, !first.uses(PlanPolicy.calendar.timeZone) {
            schedule = PlannerCardUI.checkZone
            slots = nil
        } else if let index = metrics.firstPartIndex, parts.indices.contains(index) {
            let matched = parts.filter { period.contains($0.day) }
            slots = matched.map {
                $0.day.formatted(Desktop.dateFormat) + Copy.separator + $0.clock.label + Copy.range + $0.endLabel
            }.joined(separator: Copy.line)
            if metrics.partCount == Copy.first {
                let part = parts[index]
                let when = period.unit == .day ? part.clock.label + Copy.range + part.endLabel :
                    part.day.formatted(Desktop.dateFormat) + Copy.separator + part.clock.label
                schedule = Copy.part(index + Copy.first, of: metrics.totalParts) + Copy.separator + when
            } else {
                let duration = matched.reduce(Int.zero) { $0 + $1.minutes }
                schedule = Copy.parts(metrics.partCount, of: metrics.totalParts) + Copy.separator +
                    PlanTimeModel.formatMinutes(duration)
            }
        } else {
            slots = nil
            let clock = item.plannedClock ?? card.schedule?.time.flatMap { PlanClock(date: $0) }
            if let last = parts.last {
                schedule = Copy.scheduled(last.day)
            } else if let day = item.planned ?? card.inheritedDay, let end = card.explicitEnd, end > day {
                schedule = Copy.duration(from: day, through: end, inherited: card.inheritedDay != nil,
                                         clock: period.contains(day) ? clock : nil)
            } else if let day = item.planned {
                schedule = [Copy.scheduled(day), clock?.label].compactMap { $0 }.joined(separator: Copy.separator)
            } else {
                schedule = card.schedule?.label
            }
        }
    }
}
