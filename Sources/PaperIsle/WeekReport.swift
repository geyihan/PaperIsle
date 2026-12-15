import Foundation
import IsleCore

struct WeekReportOptions: Hashable, Sendable {
    var includeNotes = false
    var includeDetails = false
    var includeNextWeek = false
}

/// Only the optional next-week section may consult the current schedule.
/// Historical completion and task titles always come from the saved inventory.
struct WeekReportInput: Sendable {
    let week: WeekSnapshot
    let previous: WeekSnapshot?
    let items: [PlanItem]
    let workScope: PlanWorkScope
    private let catalog: OmniCatalog?

    init(week: WeekSnapshot, previous: WeekSnapshot?, items: [PlanItem],
         workScope: PlanWorkScope = .init(), catalog: OmniCatalog? = nil) {
        self.week = week
        self.previous = previous
        self.items = items
        self.workScope = workScope
        self.catalog = workScope.requiresCatalog ? catalog : nil
    }

    func canReadSchedule(omniEnabled: Bool) -> Bool {
        !workScope.requiresCatalog || (omniEnabled && catalog != nil)
    }

    private typealias Format = PlanReport.Format
    private typealias Writer = PlanReport.Writer

    private enum Copy {
        static let large = Problem("报告超过 \(Policy.maxNote) 字，请减少附加内容。")
        static let title = "周复盘", range = " 至 ", saved = "快照", previous = "上周快照"
        static let notes = "复盘记录", summary = "工作总结", problems = "遇到的问题", improvements = "改进事项"
        static let tasks = "任务明细", next = "下周待办 · 实时排期"
        static let projects = "项目进展"
        static let noMaterial = Problem("本周快照及所选范围内没有可用于写作的内容。")
        static let emptyNotes = "暂无复盘文字。", emptyTasks = "本周没有任务。", emptyNext = "下周暂无待办。"
        static let noPlan = "暂无计划内任务", noExtras = "暂无临时工作"
        static let excluded = "（不计入完成率）"
        static let extra = "临时", lineBreak = "  \n", list = "- **", endBold = "**"

        static func duplicate(_ position: Int) -> String { "（同名项目 \(position)）" }

        static func progress(_ stats: WeekTotals) -> String {
            let planned = stats.total == .zero ? noPlan : "计划内完成 \(stats.finished)/\(stats.total) 项"
            return planned + Format.separator + "计划完成率 \(stats.rate)"
        }

        static func counts(_ stats: WeekTotals) -> String {
            let temporary = stats.unplanned == .zero ? noExtras : "临时完成 \(stats.extras)/\(stats.unplanned) 项"
            let cancelled = "已取消 \(stats.cancelled) 项" + (stats.cancelled > .zero ? excluded : "")
            return ["未完成 \(stats.open) 项", "延期 \(stats.delayed) 项", cancelled, temporary]
                .joined(separator: Format.separator)
        }

        static func task(_ title: String, status: PlanStatus, extra: Bool, delay: WeekDelay = .none,
                         plain: Bool = false) -> String {
            var fields = plain ? [status.label, title] : [list + status.label + endBold, ClippingMarkdown.literal(title)]
            if extra { fields.append(Self.extra) }
            if delay != .none { fields.append(delay.label) }
            return fields.joined(separator: Format.separator)
        }
    }

    private func period(options: WeekReportOptions) throws -> (title: String, days: [Date]) {
        try Task.checkCancellation()
        try WeekPolicy.validate(week.start)
        try PlanPolicy.validateDate(week.savedAt)
        let days = PlanFilter(scope: .week, focus: week.start).dates
        guard days.count == PlanPolicy.weekDays, days.first == week.start, let last = days.last,
              week.entries.count <= PlanPolicy.maxItems else { throw WeekPolicy.invalid }
        try PlanPolicy.validateDate(last)
        if let previous {
            guard previous.start == WeekPolicy.shift(week.start, by: WeekPolicy.prior) else {
                throw WeekPolicy.invalid
            }
        }
        if options.includeNotes { try week.notes.validate() }
        let title = Copy.title + Format.separator + Format.date(week.start) + Copy.range + Format.date(last)
        return (title, days)
    }

    private var comparison: String? {
        previous.map { Copy.previous + Format.separator + Copy.progress($0.stats) }
    }

    func make(options: WeekReportOptions) throws -> PlanReport {
        let (title, days) = try period(options: options)
        var output = Writer(overflow: Copy.large)
        try output.append(Copy.saved + Format.separator + Format.date(week.savedAt, time: true))
        try output.append(Format.paragraph + Copy.progress(week.stats))
        try output.append(Format.paragraph + Copy.counts(week.stats))
        if let comparison { try output.append(Format.paragraph + comparison) }
        if options.includeNotes { try writeNotes(to: &output) }
        if options.includeDetails { try writeEntries(days: days, to: &output) }
        if options.includeNextWeek { try writeSchedule(to: &output) }
        return try output.finish(title: title)
    }

    /// Build the writing draft from opted-in fields. The live plan only enters
    /// the next-week section, even for a task moved out of the archived week.
    func writingMaterial(options: WeekReportOptions) throws -> String {
        let (title, days) = try period(options: options)
        var output = ReportWritingMaterial()
        var hasContent = !week.entries.isEmpty
        try output.append(title)
        try output.append(Copy.progress(week.stats))
        try output.append(Copy.counts(week.stats))
        if let comparison { try output.append(comparison) }
        if options.includeNotes {
            for field in WeekNotes.Field.allCases {
                let value = week.notes[keyPath: field.key].clean
                guard !value.isEmpty else { continue }
                hasContent = true
                try output.append(field.rawValue)
                try output.append(value)
            }
        }
        if options.includeDetails, !week.entries.isEmpty {
            try appendDetails(days: days, to: &output)
        }
        if options.includeNextWeek {
            let next = try nextWeek()
            if !next.byDay.isEmpty {
                hasContent = true
                try output.append(Copy.next + Format.separator + next.period)
                for date in next.days {
                    guard let rows = next.byDay[date] else { continue }
                    try output.append(Format.date(date))
                    for row in rows {
                        try Task.checkCancellation()
                        try output.append(Copy.task(row.title, status: row.status, extra: row.extra, plain: true))
                    }
                }
            }
        }
        guard hasContent else { throw Copy.noMaterial }
        return try output.finish()
    }

    private func appendDetails(days: [Date], to output: inout ReportWritingMaterial) throws {
        try output.append(Copy.tasks)
        var previousDay: Int?
        var order = [String](), totals = [String: WeekTotals]()
        var names = [String: String](), counts = [String: Int]()
        for entry in week.entries {
            try Task.checkCancellation()
            guard days.indices.contains(entry.day) else { throw WeekPolicy.invalid }
            if previousDay != entry.day {
                try output.append(Format.date(days[entry.day]))
                previousDay = entry.day
            }
            try output.append(Copy.task(entry.title, status: entry.status, extra: entry.extra,
                                        delay: entry.delay, plain: true))
            guard let project = entry.project else { continue }
            if names[project.id] == nil {
                order.append(project.id)
                names[project.id] = project.name
                counts[project.name, default: .zero] += 1
            }
            totals[project.id, default: WeekTotals()].record(entry)
        }
        guard !order.isEmpty else { return }
        try output.append(Copy.projects)
        // Number duplicate leaves in snapshot order. Never expose IDs or use a
        // parent folder to tell two projects apart.
        var positions = [String: Int]()
        for id in order {
            try Task.checkCancellation()
            guard let name = names[id], let stats = totals[id] else { throw WeekPolicy.invalid }
            positions[name, default: .zero] += 1
            let suffix = counts[name, default: .zero] > 1 ? Copy.duplicate(positions[name, default: .zero]) : ""
            try output.append([name + suffix, Copy.progress(stats), Copy.counts(stats)].joined(separator: Format.separator))
        }
    }

    private func writeNotes(to output: inout Writer) throws {
        try output.append(Format.paragraph + MarkdownFormat.section.rawValue + Copy.notes)
        let notes = week.notes
        let fields = [(Copy.summary, notes.summary), (Copy.problems, notes.problems),
                      (Copy.improvements, notes.improvements)]
        var empty = true
        for (label, value) in fields where !value.clean.isEmpty {
            try Task.checkCancellation()
            empty = false
            try output.append(Format.paragraph + Format.subheading + label + Format.paragraph)
            // Escape every line independently so even a marker after a blank line stays literal.
            let lines = value.clean.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            try output.append(lines.map { ClippingMarkdown.literal(String($0)) }.joined(separator: Copy.lineBreak))
        }
        if empty { try output.append(Format.paragraph + Copy.emptyNotes) }
    }

    private func writeEntries(days: [Date], to output: inout Writer) throws {
        try output.append(Format.paragraph + MarkdownFormat.section.rawValue + Copy.tasks)
        if week.entries.isEmpty { try output.append(Format.paragraph + Copy.emptyTasks) }
        var previousDay: Int?
        for entry in week.entries {
            try Task.checkCancellation()
            guard days.indices.contains(entry.day) else { throw WeekPolicy.invalid }
            if previousDay != entry.day {
                try output.append(Format.paragraph + Format.subheading + Format.date(days[entry.day]) + Format.newline)
                previousDay = entry.day
            }
            try output.append(Format.newline + Copy.task(entry.title, status: entry.status, extra: entry.extra,
                                                         delay: entry.delay))
        }
    }

    private func nextWeek() throws -> (days: [Date], period: String, byDay: [Date: [WeekSchedule.Row]]) {
        let schedule = try WeekSchedule(items: items, start: week.start, workScope: workScope, catalog: catalog)
        let preview = try schedule.preview(WeekScheduleDraft())
        guard let first = schedule.days.first, let last = schedule.days.last else { throw WeekPolicy.invalidStart }
        return (schedule.days, Format.date(first) + Copy.range + Format.date(last), preview.byDay)
    }

    private func writeSchedule(to output: inout Writer) throws {
        let schedule = try nextWeek()
        try output.append(Format.paragraph + MarkdownFormat.section.rawValue + Copy.next)
        try output.append(Format.paragraph + schedule.period)
        if schedule.byDay.isEmpty { try output.append(Format.paragraph + Copy.emptyNext) }
        for date in schedule.days {
            guard let rows = schedule.byDay[date] else { continue }
            try output.append(Format.paragraph + Format.subheading + Format.date(date) + Format.newline)
            for item in rows {
                try Task.checkCancellation()
                try output.append(Format.newline + Copy.task(item.title, status: item.status, extra: item.extra))
            }
        }
    }
}
