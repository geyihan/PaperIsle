import Foundation
import IsleCore

/// One immutable export shared by calendar reports and saved weekly reviews.
struct PlanReport: Sendable {
    let title: String
    let body: String
    let markdown: String
    var filename: String { title }

    enum Format {
        static let empty = Problem("当前范围没有可生成报告的任务。")
        static let stale = Problem("报告范围与当前计划不一致，请重新打开报告。")
        static let large = Problem("报告超过 \(Policy.maxNote) 字，请缩短时段或缩小筛选范围。")
        static let maxPath = PlanPolicy.maxDepth * (PlanPolicy.maxFacet + PlanPolicy.separator.count)
        // Folder, project and tag paths, plus disambiguation and headings.
        static let maxCustomer = OmniFolderIndex.labelLimit
        static let customer = "客户范围"
        static let workScope = "已应用工作范围"
        static let temporary = "临时工作"
        static let reservation = "分段排期", timeRange = "–"
        static let separator = " · ", union = "、", newline = "\n", paragraph = "\n\n"
        static let scope = "全部来源", all = "全部", heading = "# ", subheading = "### ", space = " "
        enum Section: String, CaseIterable {
            case planned = "\n## 计划内任务\n\n"
            case extra = "\n## 临时工作\n\n"
            case cancelled = "\n## 已取消任务\n\n"

            func includes(_ item: PlanItem) -> Bool {
                guard !item.missing else { return false }
                guard item.status.countsAsWork else { return self == .cancelled }
                return self == (item.extra ? .extra : .planned)
            }
        }
        static let monthPattern = "%04d-%02d", dayPattern = "%04d-%02d-%02d", timePattern = " %02d:%02d"

        static func date(_ value: Date, month: Bool = false, time: Bool = false) -> String {
            let cal = PlanPolicy.calendar
            let year = cal.component(.year, from: value), number = cal.component(.month, from: value)
            if month { return String(format: monthPattern, year, number) }
            let day = String(format: dayPattern, year, number, cal.component(.day, from: value))
            guard time else { return day }
            return day + String(format: timePattern, cal.component(.hour, from: value), cal.component(.minute, from: value))
        }

        static func name(_ filter: PlanFilter) throws -> String {
            switch filter.scope {
            case .day: return "日报" + separator + date(filter.focus)
            case .month: return "月报" + separator + date(filter.focus, month: true)
            case .unscheduled: return "未排期清单" + separator + date(.now)
            case .week, .review:
                if filter.isDailyReview { return "单日复盘" + separator + date(filter.focus) }
                let days = filter.dates
                guard let first = days.first, let last = days.last else { throw stale }
                let kind = filter.scope == .review ? "整周复盘" : "周报"
                return kind + separator + date(first) + " 至 " + date(last)
            }
        }

        static func summary(_ stats: PlanStats, scope: PlanScope) -> String {
            var lines = [String]()
            if scope == .review { lines.append("按最初计划日归档，状态以当前记录为准。\n") }
            let progress = stats.total > .zero ? "计划内完成 \(stats.finished)/\(stats.total) 项" : "暂无计划内任务"
            lines.append(progress + separator + "计划完成率 \(stats.rate)\n")
            if stats.total > .zero {
                lines.append("- 进行中 \(stats.running) 项 · 未开始 \(stats.waiting) 项")
                lines.append("- 按时完成 \(stats.onTime) 项 · 晚完成 \(stats.late) 项 · 时间未知 \(stats.unknownTime) 项")
            }
            let extras = stats.unplanned > .zero ? "临时完成 \(stats.extras)/\(stats.unplanned) 项" : "暂无临时工作"
            lines.append("- \(extras) · 改期 \(stats.postponed) 次")
            if stats.cancelled > .zero { lines.append("- 已取消 \(stats.cancelled) 项，不计入完成率、临时工作和改期次数") }
            return lines.joined(separator: newline) + newline
        }

        static func task(_ item: PlanItem, in span: DateInterval, includeReasons: Bool,
                         showOrigin: Bool = false, running: Bool = false) -> String {
            let status = item.displayedStatus(running: running)
            var fields = ["- **\(status.label)**", ClippingMarkdown.literal(item.title)]
            if showOrigin { fields.append(item.origin.label) }
            fields += timing(item, in: span)
            if includeReasons, let move = item.moves.last(where: { $0.from != nil }) {
                fields.append("最近改期原因 " + ClippingMarkdown.literal(move.reason))
            }
            return fields.joined(separator: separator) + newline
        }

        static func parts(_ item: PlanItem, in span: DateInterval) -> [PlanSchedulePart] {
            item.scheduleParts?.filter { $0.day >= span.start && $0.day < span.end } ?? []
        }

        static func timing(_ item: PlanItem, in span: DateInterval) -> [String] {
            var fields = [String]()
            if let original = item.original,
               item.planned.map({ PlanPolicy.calendar.isDate(original, inSameDayAs: $0) }) != true {
                fields.append("原定 " + date(original))
                fields.append(item.planned.map { "改至 " + date($0) } ?? "移回未排期")
            }
            let reservations = parts(item, in: span).map { part in
                date(part.day) + space + part.clock.label + timeRange + part.endLabel
            }
            if !reservations.isEmpty {
                fields.append(reservation + space + reservations.joined(separator: union))
            }
            if let due = item.due { fields.append("截止 " + date(due, time: true)) }
            if item.status == .done {
                fields.append(item.completed.map { "完成 " + date($0) } ?? "完成时间未知")
            }
            return fields
        }
    }

    /// Bound intermediate allocations as well as the final Markdown document.
    struct Writer {
        private var text = ""
        private var count = 0
        private let overflow: Problem
        private let layout: ReportLayout?
        private let audience: DeliveryDraft.Audience
        private var field = ReportLayout.Field.overview
        private var parts = [ReportLayout.Field: String]()
        private var byteCount = 0

        init(overflow: Problem = Format.large, layout: ReportLayout? = nil,
             audience: DeliveryDraft.Audience = .team) {
            self.overflow = overflow
            self.layout = layout
            self.audience = audience
        }

        mutating func begin(_ field: ReportLayout.Field) {
            self.field = field
        }

        mutating func append(_ value: String) throws {
            if let layout, !layout.contains(field) { return }
            count += value.count
            byteCount += value.utf8.count
            guard count <= Policy.maxNote, byteCount <= Policy.maxRecord else {
                throw overflow
            }
            if layout != nil { parts[field, default: ""].append(value) }
            else { text.append(value) }
        }

        func finish(title: String) throws -> PlanReport {
            try Task.checkCancellation()
            if let layout {
                try layout.validate()
                guard layout.audience == audience else { throw ReportLayout.Labels.invalid }
                var result = Writer(overflow: overflow)
                for block in layout.blocks {
                    try Task.checkCancellation()
                    guard let content = parts[block.field]?.clean, !content.isEmpty else { continue }
                    try result.append(MarkdownFormat.section.rawValue + ClippingMarkdown.literal(block.heading) + Format.paragraph)
                    if !block.note.clean.isEmpty {
                        try result.append(ClippingMarkdown.literal(block.note) + Format.paragraph)
                    }
                    try result.append(content + Format.paragraph)
                }
                guard !result.text.isEmpty else { throw Format.empty }
                return try result.finish(title: layout.title, markdownTitle: ClippingMarkdown.literal(layout.title))
            }
            return try finish(title: title, markdownTitle: title)
        }

        private func finish(title: String, markdownTitle: String) throws -> PlanReport {
            try Task.checkCancellation()
            try PlanPolicy.check(title, "报告标题", limit: Policy.maxName)
            let body = text.clean
            let markdown = Format.heading + markdownTitle + Format.paragraph + body
            guard markdown.count <= Policy.maxNote, markdown.utf8.count <= Policy.maxRecord else { throw overflow }
            try MarkdownPolicy.validate(markdown)
            return PlanReport(title: title, body: body, markdown: markdown)
        }

        mutating func header(page: PlanProjection, filter: PlanFilter, group: PlanGroup) throws {
            let source = page.customer?.sources.label ?? filter.source?.label ?? Format.scope
            try append(source + Format.separator)
            if page.workScope.active { try append(Format.workScope + Format.separator) }
            if let label = page.customerLabel {
                try PlanPolicy.check(label, Format.customer, limit: Format.maxCustomer)
                try append(Format.customer + Format.space + ClippingMarkdown.literal(label) + Format.separator)
            }
            if page.selected.isEmpty {
                try append(Format.all + group.label)
            } else {
                try append(group.label + Format.space)
                var seen = Set<String>()
                for bucket in page.buckets where page.selected.contains(bucket.id) {
                    try Task.checkCancellation()
                    try PlanPolicy.check(bucket.path, group.label, limit: Format.maxPath)
                    if !seen.isEmpty { try append(Format.union) }
                    guard seen.insert(bucket.id).inserted else { throw Format.stale }
                    try append(ClippingMarkdown.literal(bucket.path))
                }
                guard seen == page.selected else { throw Format.stale }
            }
            try append(Format.paragraph + Format.summary(page.stats, scope: filter.scope))
        }

        mutating func section(_ days: [PlanDay], kind: Format.Section, filter: PlanFilter, includeReasons: Bool,
                              showOrigin: Bool = false, runningIDs: Set<UUID> = []) throws {
            var wroteHeading = false
            var firstDay = true
            var written = Set<UUID>()
            let span = filter.interval
            for day in days {
                var started = false
                for item in day.items where kind.includes(item) {
                    try Task.checkCancellation()
                    guard written.insert(item.id).inserted else { continue }
                    if !wroteHeading {
                        try append(kind.rawValue)
                        wroteHeading = true
                    }
                    if !started && filter.scope != .unscheduled {
                        if !firstDay { try append(Format.newline) }
                        try append(Format.subheading + Format.date(day.date) + Format.paragraph)
                        started = true
                        firstDay = false
                    }
                    try append(Format.task(item, in: span, includeReasons: includeReasons, showOrigin: showOrigin,
                                           running: runningIDs.contains(item.id)))
                }
            }
        }
    }

    private static func validatedTitle(page: PlanProjection, filter: PlanFilter) throws -> String {
        try Task.checkCancellation()
        try PlanPolicy.validateDate(filter.focus)
        guard page.customer == filter.customer, (page.customerLabel == nil) == (filter.customer == nil),
              page.includesCancelled == filter.includesCancelled,
              page.rows.count <= PlanPolicy.maxItems, page.days.map(\.date) == filter.dates,
              page.selected == filter.selected
        else { throw Format.stale }
        let span = filter.interval, scheduled = filter.scope != .unscheduled
        if let scope = filter.customer {
            try scope.validate()
            guard filter.source == nil || filter.source == scope.sources.planOrigin else { throw Format.stale }
        }
        // A task appears in rows once, in first-day order. Each subsequent
        // appearance must match the same snapshot and consume exactly one
        // remaining reservation day. Reviews still use the original day only.
        var positions = [UUID: Int]()
        var remaining = [UUID: Set<Date>]()
        let calendar = PlanPolicy.calendar
        for day in page.days {
            for item in day.items {
                try Task.checkCancellation()
                if let index = positions[item.id] {
                    guard page.rows[index] == item, remaining[item.id]?.remove(day.date) != nil
                    else { throw Format.stale }
                    continue
                }
                let index = positions.count
                guard index < page.rows.count, page.rows[index] == item else { throw Format.stale }
                positions[item.id] = index
                try item.validate()
                if let scope = filter.customer {
                    guard scope.sources.includes(item.origin), let project = item.project,
                          scope.projectID == nil || scope.projectID == project.id,
                          scope.tagID.map({ tag in item.tags.contains { $0.id == tag } }) ?? true else {
                        throw Format.stale
                    }
                }
                guard !item.missing, page.workScope.includes(item), item.status.countsAsWork || filter.includesCancelled,
                      filter.source == nil || filter.source == item.origin else {
                    throw Format.stale
                }
                if item.scheduleParts != nil && filter.scope != .review {
                    var dates = Set(Format.parts(item, in: span).map { calendar.startOfDay(for: $0.day) })
                    guard scheduled, dates.remove(day.date) != nil else { throw Format.stale }
                    if !dates.isEmpty { remaining[item.id] = dates }
                    continue
                }
                let date = filter.scope == .review ? item.original ?? item.planned : item.planned
                if let date {
                    guard scheduled, date >= span.start, date < span.end,
                          calendar.isDate(day.date, inSameDayAs: date) else { throw Format.stale }
                } else if scheduled { throw Format.stale }
            }
        }
        let stats = page.stats
        guard positions.count == page.rows.count, remaining.values.allSatisfy(\.isEmpty),
              stats == PlanStats(page.rows, runningIDs: page.runningIDs) else { throw Format.stale }
        guard stats.hasReportRows else { throw Format.empty }
        return try Format.name(filter)
    }

    static func make(page: PlanProjection, filter: PlanFilter, group: PlanGroup,
                     includeReasons: Bool = false) throws -> PlanReport {
        let title = try validatedTitle(page: page, filter: filter)
        var output = Writer()
        try output.header(page: page, filter: filter, group: group)
        for kind in Format.Section.allCases {
            try output.section(page.days, kind: kind, filter: filter, includeReasons: includeReasons,
                               showOrigin: filter.customer?.sources == .all, runningIDs: page.runningIDs)
        }
        return try output.finish(title: title)
    }

    /// Calendar reports are organized by scheduled day, not completion time.
    /// Omit paths, grouping labels and free-form reasons, even if exported.
    static func writingMaterial(page: PlanProjection, filter: PlanFilter) throws -> String {
        guard ReportWritingScope(calendar: filter.scope) != nil else { throw Format.stale }
        var result = ReportWritingMaterial()
        try result.append(validatedTitle(page: page, filter: filter))
        try result.append(Format.summary(page.stats, scope: filter.scope))
        var written = Set<UUID>()
        let span = filter.interval
        for day in page.days {
            var header = false
            for item in day.items where !item.missing {
                try Task.checkCancellation()
                guard written.insert(item.id).inserted else { continue }
                if !header {
                    try result.append(Format.date(day.date))
                    header = true
                }
                var fields = [item.displayedStatus(running: page.runningIDs.contains(item.id)).label]
                if item.extra { fields.append(Format.temporary) }
                if filter.customer?.sources == .all { fields.append(item.origin.label) }
                fields.append(item.title)
                fields += Format.timing(item, in: span)
                try result.append(fields.joined(separator: Format.separator))
            }
        }
        return try result.finish()
    }
}
