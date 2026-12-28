import Foundation
import IsleCore

enum PeriodUI {
    static let reports = "周报与月季报", entry = "工作月报与季报", symbol = "calendar.badge.checkmark"
    static let month = "工作月报", quarter = "工作季报", filter = "调整筛选…", date = "周期内日期"
    static let hint = "按完成时间生成工作周报、月报或季报。", range = " 至 "
    static let kind = "报告类型", previous = "上一期", next = "下一期"
    static let priorIcon = "chevron.left", nextIcon = "chevron.right"
    static let stale = "计划或工作范围已变化。手写内容仍保留，请重新打开报告。"
    static let applied = "按当前归属和可核对任务重算。父子任务分别计数，末级交付排除父任务。"
    static let coverage = "完成任务累计工时", plan = "期内计划且期内完成"
    static let boundary = "以下遗留与下期安排取当前未完成任务。"
    static let totals = "实际完成", leaves = "末级交付", noPlan = "无排期完成", carry = "跨期完成", extra = "临时完成"
    static let extraNote = "临时完成可与跨期完成、无排期完成重叠。"
    static let late = "超期完成", current = "进行中", empty = "未记录", table =
        "| 月份 | 实际完成 | 末级交付 | 期内计划且完成 | 完成率 |\n| --- | ---: | ---: | ---: | ---: |\n"
    static let listed = "列出", delayed = "仍逾期", limit = "截至"
    static let size = CGSize(width: 840, height: 570)
    static let panel: CGFloat = 290, gap: CGFloat = 10, margin: CGFloat = 16
    static let note = "请核对当前客户、来源及所选明细后再输出"
    static let body = "Markdown 预览"
    static let summary = "工作总结"
    static let customers = "月季报与客户趋势", trends = "客户趋势", includeTrend = "写入客户趋势摘要"
    static let comparison = "按当前归属统计实际完成。进行中按相同天数和当地时间截取，缺少对应日时不比较。无记录不代表当时没有工作。"
}

extension PeriodPage {
    private typealias F = PlanReport.Format
    private typealias UI = PeriodUI

    func report(draft: PeriodDraft, layout: ReportLayout?) throws -> PlanReport {
        if let insights { return try insights.report(draft: draft, layout: layout) }
        try draft.validate(for: context.kind)
        try layout?.validate()
        let period = facts.period
        guard period.calendar.timeZone == .current, context.zone == TimeZone.current.identifier,
              let last = period.calendar.date(byAdding: .day, value: -1, to: period.end) else { throw F.stale }
        let kind = context.kind == .month ? UI.month : UI.quarter
        let dates = F.date(period.start) + UI.range + F.date(last)
        let title = kind + F.separator + dates
        var writer = PlanReport.Writer(layout: layout)
        let status = period.now < period.end ? F.separator + UI.current : ""
        if layout != nil { try writer.append(title + F.paragraph) }
        try writer.append(ClippingMarkdown.literal(scope) + status + F.paragraph)
        try writer.append(UI.limit + F.date(period.now, time: true) + F.separator + UI.applied + F.paragraph)
        let counts = [
            UI.totals + " \(facts.completed.count)", UI.leaves + " \(facts.leaf)",
            UI.carry + " \(facts.carried)", UI.noPlan + " \(facts.unscheduled)",
            UI.extra + " \(facts.extra)", UI.late + " \(facts.late)"
        ]
        try writer.append(counts.joined(separator: F.separator) + F.paragraph)
        try writer.append(UI.extraNote + F.paragraph)
        try writer.append(UI.plan + " \(facts.finished)/\(facts.planned)" + F.separator + facts.rate + F.paragraph)
        let time = facts.recorded == .zero ? UI.empty : DeliveryUI.actualDuration(facts.actualSeconds)
        try writer.append(UI.coverage + " \(time)（\(facts.recorded)/\(facts.completed.count)）" + F.paragraph)
        if !months.isEmpty {
            try writer.append(UI.table)
            for m in months {
                let month = F.date(m.period.start, month: true)
                try writer.append("| \(month) | \(m.completed.count) | \(m.leaf) | \(m.finished)/\(m.planned) | \(m.rate) |\n")
            }
            try writer.append(F.paragraph)
        }

        func begin(_ field: ReportLayout.Field) throws {
            writer.begin(field)
            if layout == nil { try writer.append(F.paragraph + MarkdownFormat.section.rawValue + field.label + F.paragraph) }
        }
        func includes(_ field: ReportLayout.Field) -> Bool {
            layout?.contains(field) != false
        }
        if !draft.summary.clean.isEmpty {
            try begin(.summary)
            for line in draft.summary.components(separatedBy: F.newline) {
                try writer.append(ClippingMarkdown.literal(line) + F.newline)
            }
        }
        if draft.includeTrend {
            guard !trends.isEmpty else { throw F.stale }
            if includes(.trend) {
                try begin(.trend)
                try writer.append(UI.comparison + F.paragraph)
                for trend in trends {
                    try Task.checkCancellation()
                    try writer.append(MarkdownFormat.list.rawValue + ClippingMarkdown.literal(trend.label)
                                      + F.separator + trend.summary + F.newline)
                }
            }
        }
        var remaining = draft.highlights
        let showResults = includes(.results)
        if showResults {
            try begin(.results)
            let listed = remaining?.count ?? facts.completed.count
            try writer.append(UI.listed + " \(listed)/\(facts.completed.count)" + F.paragraph)
        }
        func row(_ item: PlanItem, at: Date?) throws {
            try Task.checkCancellation()
            var fields = [String]()
            if let at { fields.append(F.date(at)) }
            if context.filter.sources == .all { fields.append(item.origin.label) }
            if context.folders != nil, let id = item.project?.id, let customer = customerByProject[id] {
                fields.append(ClippingMarkdown.literal(customer))
            }
            if let project = item.project { fields.append(ClippingMarkdown.literal(project.name)) }
            if item.extra { fields.append(item.status == .done ? UI.extra : F.temporary) }
            fields.append(ClippingMarkdown.literal(item.title))
            try writer.append(MarkdownFormat.list.rawValue + fields.joined(separator: F.separator) + F.newline)
        }
        if showResults || remaining?.isEmpty == false {
            for item in facts.completed {
                try Task.checkCancellation()
                if remaining != nil {
                    guard remaining?.remove(item.reviewIdentity) != nil else {
                        if remaining?.isEmpty == true { break }
                        continue
                    }
                }
                if showResults { try row(item, at: item.completed) }
                if remaining?.isEmpty == true { break }
            }
        }
        guard remaining?.isEmpty != false else { throw F.stale }
        if draft.includeOverdue == true && !facts.overdue.isEmpty && includes(.overdue) {
            try begin(.overdue)
            try writer.append(UI.boundary + F.paragraph)
            for item in facts.overdue { try row(item, at: item.due) }
        }
        if draft.includeNext && !facts.upcoming.isEmpty && includes(.next) {
            try begin(.next)
            for item in facts.upcoming { try row(item, at: item.planned) }
        }
        return try writer.finish(title: title)
    }
}
